"""
Librarian: Tidy Up the Arcane Library — Archipelago World implementation.

Wires Items + Locations + Options into AP and produces a solvable seed.

Per-seed orderings randomized in generate_early():
  - series_order[i]   = series name unlocked at position i in the global
                        series queue. Each Progressive Series Unlock
                        advances the queue by `series_per_unlock` (default 5).
  - shelf_order[s][i] = bookcase index opened by the (i+1)-th Progressive
                        Shelf Unlock (s) item.

Section access is implicit: a section is reachable once the player holds
≥1 Progressive Shelf Unlock for it. Each subsequent unlock reveals the
next bookcase within that section.

Starting state (precollected):
  - 1× Progressive Shelf Unlock (starting_section) → first bookcase visible
  - 2× Progressive Series Unlock                   → 10 starting series

Access rules enforce solvability; AP's generator places progression items
in spheres that satisfy the rules.
"""

from typing import Any, ClassVar
import bisect
from bisect import bisect_right as _bisect_right
import math

from BaseClasses import MultiWorld, Region, Tutorial, ItemClassification, CollectionState
from worlds.AutoWorld import World, WebWorld
from worlds.generic.Rules import set_rule, add_rule, add_item_rule
from Fill import fill_restrictive, FillError, sweep_from_pool
from Options import OptionError

from . import data
from .Items import (
    LibrarianItem,
    LibrarianItemCategory,
    item_dictionary,
    item_name_groups,
    ITEM_QUANTITIES,
    ITEM_ID_BASE,
    _filler_items,
    series_unlock_item_name,
    book_item_name,
    series_bundle_name,
    book_bundle_name,
)
from .Locations import (
    LibrarianLocation, LibrarianRegion,
    LibrarianLocationCategory,
    location_dictionary,
    location_name_groups,
    total_real_locations,
    section_completion_name,
    levelup_name,
    chest_open_name,
    ROW_COMPLETION_THRESHOLDS,
    BOOK_COMPLETION_THRESHOLDS,
    _book_name,
    _row_locations,
    _row_completion_locations,
    _section_locations,
    _floor_locations,
    _levelup_locations,
    _chest_locations,
    _book_completion_locations,
    _goal_locations,
)
from .Options import TRAPS_BUILT, LibrarianOptions, LibrarianSettings, option_groups

# Item names used as constants below (avoids typos)
ITEM_PROG_SERIES  = "Progressive Series Unlock"
ITEM_PROG_BUNDLE  = "Progressive Book Bundle"

# The 5 Major Magic item names. Used by create_items/_create_items_book to size
# and cap the Major Magic pool; they no longer gate any location (feasible_rows
# never modelled magic).
# A TUPLE, not a set: this is iterated, and max() over it breaks ties by iteration order.
# Python randomises string hashing per process, so a set here picked a different skill to
# trim whenever two were tied -- the same seed generating a different pool run to run.
_MAJOR_MAGIC_NAMES = (
    "Progressive Sort", "Progressive Shelf Guide", "Progressive Insight",
    "Progressive Auto-Shelving", "Progressive Assemble",
)

# Prefix of every individual series-unlock item name (Items.series_unlock_item_name).
_SERIES_ITEM_PREFIX = "Series Unlock: "


_SKILL_NAMES = ("Sort", "Shelf Guide", "Insight", "Auto-Shelving", "Assemble")


def _trap_names() -> list:
    """Fatigue items, the only trap category. First to be dropped when the pool overshoots."""
    return [f"{n} Fatigue Trap" for n in _SKILL_NAMES]


def _mastery_names() -> list:
    """Skill Mastery items -- useful, but they only extend a skill already at its native max,
    so they are the cheapest useful thing to lose before the bag and base magic."""
    return [f"{n} Mastery" for n in _SKILL_NAMES]


def _buffs_traps_quantities() -> dict:
    """{item_name: qty} for the buff items every mode adds: Skill Mastery and Book Capacity (both
    useful). Every skill gets its full 5-item Mastery set -- the pool now keeps all Major Magic so
    each skill maxes, and the client treats Mastery as extra skill levels past the native max.
    Traps are not here: they are made from filler afterwards (_convert_traps)."""
    q: dict = {}
    for name in _SKILL_NAMES:
        q[f"{name} Mastery"] = 5
    q["+2 Book Capacity"] = 8
    q["+3 Book Capacity"] = 3
    return q


# Full-goal invariant: the goal requires mm >= levels_kept (= MAX_PLAYER_LEVEL at
# the full goal), so the five Major Magic skills must be able to supply that many
# levels between them. These are independent data tables; pin the invariant here
# so a future edit that lowers a skill max or grows XP_CURVE fails loudly at world
# load instead of silently making the full goal unwinnable.
assert (sum(data.SKILL_MAX_LEVELS[a] for a in data.MAJOR_MAGIC_ABILITIES)
        >= data.MAX_PLAYER_LEVEL), (
    "Major Magic levels < MAX_PLAYER_LEVEL: the full goal would demand more "
    "magic than the pool can supply.")


def _librarian_carry_state(source: CollectionState, ret: CollectionState) -> CollectionState:
    """CollectionState.copy() rebuilds a fresh state and drops __dict__ extras,
    so a sweep-copy would lose our per-state stamp caches and the incremental
    feasible_books counter (reset to 0 -> wrong logic). Registered into
    additional_copy_functions to carry our _librarian_* keys across copies."""
    rd = ret.__dict__
    for k, v in source.__dict__.items():
        if k.startswith("_librarian_"):
            rd[k] = v
    return ret


if _librarian_carry_state not in CollectionState.additional_copy_functions:
    CollectionState.additional_copy_functions.append(_librarian_carry_state)


def shelf_unlock_name(section_id: str) -> str:
    return f"Progressive Shelf Unlock ({section_id})"


def section_unlock_name(section_id: str) -> str:
    return f"Section Unlock ({section_id})"


def _compute_shelf_req(section, cells_per_case: int) -> dict[tuple[str, str], int]:
    """Compute shelf_req for every series in a section.

    Strategy:
      - Uniform-volume section: spread series evenly across bookcase_count.
      - Mixed volume that fits in bookcase_count: smaller-vol cases unlock
        first; each volume group occupies ceil(group_count / cells_per_case)
        cases, ordered ascending.
      - Otherwise (e.g. 1-case sections that mix vols): all series get
        shelf_req=1 (only one case to unlock).
    """
    out: dict[tuple[str, str], int] = {}
    by_vol: dict[int, list] = {}
    for s in section.series:
        by_vol.setdefault(s.volumes, []).append(s)

    # Uniform: simple even spread
    if len(by_vol) == 1:
        bs = max(1, math.ceil(section.shelf_count / section.bookcase_count))
        for i, s in enumerate(section.series):
            out[(section.id, s.name)] = (i // bs) + 1
        return out

    # Mixed: see if per-volume groups fit the available cases.
    sorted_vols = sorted(by_vol.keys())
    cases_per_group = [
        (v, math.ceil(len(by_vol[v]) / cells_per_case)) for v in sorted_vols
    ]
    total_cases = sum(c for _, c in cases_per_group)

    if total_cases <= section.bookcase_count:
        case_idx = 1
        for v, n_cases in cases_per_group:
            series_list = by_vol[v]
            for i, s in enumerate(series_list):
                out[(section.id, s.name)] = case_idx + (i // cells_per_case)
            case_idx += n_cases
        return out

    # Doesn't fit (e.g. single-case section with mixed vols). Single case
    # holds everything → shelf_req=1 for all.
    for s in section.series:
        out[(section.id, s.name)] = 1
    return out

GOAL_LOCATION_NAME = "Library Tidied"
VICTORY_ITEM_NAME = "Victory"


# ============================================================================
# WebWorld (display info on the AP web frontend)
# ============================================================================

class LibrarianWeb(WebWorld):
    theme = "stone"
    option_groups = option_groups
    setup_en = Tutorial(
        "Multiworld Setup Guide",
        "A guide to setting up the Archipelago Librarian randomizer on your computer.",
        "English",
        "setup_en.md",
        "setup/en",
        ["Str8UpWHITE64"],
    )
    game_info_languages = ["en"]
    tutorials = [setup_en]


# ============================================================================
# LibrarianWorld
# ============================================================================

class LibrarianWorld(World):
    """
    Sort 3072 books across 400 shelves in 31 themed sections, gated by
    AP-delivered series/shelf unlocks. Major Magic skills are progression
    items (gate level-ups). Minor Magic abilities (Jump/Run/Bag/Bag2) are
    NOT AP items — the player gets each ability natively by opening its
    chest; the chest opening fires the AP location check.
    """

    game = "Librarian Tidy Up the Arcane Library"
    options_dataclass = LibrarianOptions
    options: LibrarianOptions
    settings: ClassVar[LibrarianSettings]
    web = LibrarianWeb()
    topology_present = True
    required_client_version = (0, 5, 0)

    item_name_to_id = LibrarianItem.get_name_to_id()
    location_name_to_id = LibrarianLocation.get_name_to_id()
    item_name_groups = item_name_groups
    location_name_groups = location_name_groups

    # Per-seed state populated in generate_early().
    series_order: list[str]
    book_order: list[str]
    shelf_order: dict[str, list[int]]
    starting_section: str
    starting_section_b: "str | None"
    starting_series: list[str]
    series_req: dict[str, int]
    shelf_req: dict[tuple[str, str], int]

    def __init__(self, multiworld: MultiWorld, player: int):
        super().__init__(multiworld, player)
        self.series_order = []
        self.shelf_order = {}
        self.starting_section = ""
        self.starting_section_b: str | None = None
        self.starting_series = []
        self.starting_book_names = []  # booksanity: random books precollected at start
        self.series_req = {}
        self.shelf_req = {}
        # Per-state cache/counter keys, precomputed so the collect/remove hot
        # path never re-formats them.
        self._stamp_key = f"_librarian_stamp_{player}"
        self._bookcount_key = f"_librarian_bookcount_{player}"
        # individual mode: O(1) count of held series items (== feasible_rows, since
        # all shelves are precollected so has(shelf) is always true).
        self._seriescount_key = f"_librarian_seriescount_{player}"
        # Held series groups / book bundles, as frozensets replaced on every change so
        # the copy hook can carry them by reference. A fungible copy counts as "the next
        # group", a numbered bundle as its own number, so one set serves both shapes.
        self._sgroups_key = f"_librarian_sgroups_{player}"
        self._bbundles_key = f"_librarian_bbundles_{player}"
        self._bgate_key = f"_librarian_bgate_{player}"
        self._bser_key = f"_librarian_bser_{player}"
        self._brow_key = f"_librarian_brow_{player}"
        self._is_book_sanity = False  # set in generate_early

    # Sections in the active goal scope. Floor goals filter the pool to
    # one floor; everything else (full / custom) keeps all 31 sections.
    # If we're in UT regen mode, the goal comes from passthrough slot_data
    # (options are defaults at that point).
    @property
    def enabled_skills(self) -> tuple:
        """Magic skills this seed may hand out, in the canonical order.

        Ordered, never a set: what survives here decides pool contents, and set order is
        not stable between processes. UT-aware, since options hold defaults on a re-gen."""
        pt = self._ut_passthrough()
        if pt and "magic_skills_enabled" in pt:
            keep = set(pt["magic_skills_enabled"])
        else:
            keep = set(self.options.magic_skills_enabled.value)
        return tuple(n for n in _SKILL_NAMES if n in keep)

    def _optional_quantities(self) -> dict:
        """The buff/trap block, minus anything belonging to a skill that is turned off."""
        return self._drop_disabled_skills(dict(_buffs_traps_quantities()))

    def _enabled_magic_names(self) -> tuple:
        """Progressive item names for the skills this seed keeps."""
        return tuple(f"Progressive {n}" for n in self.enabled_skills)

    def _drop_disabled_skills(self, quantities: dict) -> dict:
        """Strip every item belonging to a skill the player turned off, and with vanilla_caps
        every item that lifts a skill or the bag past the base game's maximum.

        Magic and capacity are useful and never gate anything, so this cannot affect logic; each
        pool builder pads back to the location count with filler afterwards."""
        keep = self.enabled_skills
        for name in _SKILL_NAMES:
            if name in keep:
                continue
            for item in (f"Progressive {name}", f"{name} Mastery", f"{name} Fatigue Trap"):
                quantities.pop(item, None)
        if self.options.vanilla_caps:
            for name in _SKILL_NAMES:
                quantities.pop(f"{name} Mastery", None)
            quantities.pop("+2 Book Capacity", None)
            quantities.pop("+3 Book Capacity", None)
        return quantities

    def _custom_goal_count(self, books: bool) -> int:
        """The custom goal's row or book count, as the seed was built. slot_data carries it;
        a tracker re-gen would otherwise hold the options' defaults (200 rows, 1500 books)."""
        if books:
            return self._ut_opt("goal_book_threshold", self.options.custom_goal_book_count)
        return self._ut_opt("goal_row_threshold", self.options.custom_goal_row_count)

    @property
    def goal_value(self) -> int:
        """The goal this seed was built with.

        Options hold DEFAULTS during a tracker re-gen, so reading options.goal there makes
        the tracker model a full-library run for a seed that was actually floor or custom.
        slot_data carries it; the passthrough wins whenever it is present."""
        pt = self._ut_passthrough()
        if pt and "goal" in pt:
            return int(pt["goal"])
        return int(self.options.goal.value)

    @property
    def active_sections(self) -> list[data.Section]:
        pt = getattr(self.multiworld, "re_gen_passthrough", {}).get(
            "Librarian Tidy Up the Arcane Library", {}
        )
        if pt and "goal" in pt:
            v = pt["goal"]
        else:
            v = self.goal_value
        if v == self.options.goal.option_floor_1:
            return [s for s in data.SECTIONS if s.floor == 1]
        if v == self.options.goal.option_floor_2:
            return [s for s in data.SECTIONS if s.floor == 2]
        if v == self.options.goal.option_custom:
            # UT re-gen: unlike the floor goals, this set is a seeded roll and cannot be
            # re-derived from the options, so fill_slot_data emits it and we read it back.
            ids = pt.get("active_sections") if pt else None
            if ids:
                keep = set(ids)
                return [s for s in data.SECTIONS if s.id in keep]
            return self._custom_active_sections()
        return list(data.SECTIONS)

    def _custom_active_sections(self) -> list[data.Section]:
        """Sections kept for a custom goal: enough to cover the goal plus
        spare_book_item_percent slack, and no more.

        A custom goal only needs its own count, so every section past that is surplus --
        checks that still hold items, and in a multiworld can hold another game's
        progression, which then waits on a check this player has no reason to do. Trimming
        the world is what stops that, rather than trying to force those checks to filler:
        in individual/booksanity every series IS a check, so there is no filler to move
        there anyway.

        Whole sections only. A partially included section could never complete its section
        check, and the same whole-section shape is what the floor goals already rely on.
        Measured in books under booksanity and rows otherwise, matching what that mode's
        goal actually counts.
        """
        cached = getattr(self, "_custom_sections_cache", None)
        if cached is not None:
            return cached

        # Counted the way the seed CHECKS, not the way it unlocks: a custom goal of 200 on a
        # by-book seed means 200 books, and trimming the seed by rows there would leave it
        # holding sections the goal never reaches.
        book_mode = not self.check_by_series
        if book_mode:
            need = self.options.custom_goal_book_count.value
            size = lambda s: s.volume_count
        else:
            need = self.options.custom_goal_row_count.value
            size = lambda s: s.shelf_count
        library_total = sum(size(s) for s in data.SECTIONS)
        # Clamp to the library. Both the goal itself and the slack can be asked for beyond what
        # exists -- 400 rows plus 10% is 440 -- and an uncapped target just means "keep
        # everything" while reading like a real number in logs and in the section maths.
        need = min(need, library_total)
        target = min(
            math.ceil(need * (1 + self._ut_opt("spare_book_item_percent",
                                                self.options.spare_book_item_percent) / 100)),
            library_total,
        )

        pool = list(data.SECTIONS)
        self.random.shuffle(pool)
        kept, total = [], 0
        for sec in pool:
            if total >= target:
                break
            kept.append(sec)
            total += size(sec)
        if not kept:                      # target 0 cannot leave an empty world
            kept = [pool[0]]
        # Restore declaration order so section/floor grouping downstream is stable.
        keep_ids = {s.id for s in kept}
        kept = [s for s in data.SECTIONS if s.id in keep_ids]
        self._custom_sections_cache = kept
        return kept

    @property
    def active_section_ids(self) -> set[str]:
        return {s.id for s in self.active_sections}

    @property
    def max_reachable_rows(self) -> int:
        """Rows this seed actually contains: the bound for the level-up + milestone
        filter in create_regions.

        Just the rows in the active sections, for every goal. It used to answer the
        player's chosen row count under a custom goal, which stopped being true once
        2.0.2 began trimming the seed: it claimed 200 rows while the world held about
        60, so create_regions made level locations nothing could reach and generation
        failed its accessibility check. active_sections is already the trimmed,
        UT-aware set, so deriving from it cannot drift again."""
        return sum(s.shelf_count for s in self.active_sections)

    # ------------------------------------------------------------------
    # BookSanity (book_sanity) helpers
    # ------------------------------------------------------------------

    @property
    def book_sanity(self) -> bool:
        pt = self._ut_passthrough()
        if pt and "book_sanity" in pt:
            return bool(pt["book_sanity"])
        return (self.options.unlock_mode.value
                == self.options.unlock_mode.option_individual_book_unlocks)

    @property
    def random_bundle(self) -> bool:
        """random_book_bundle: books arrive in fungible Progressive Book Bundle items.

        The unlock granularity is coarse, the CHECK granularity is still per-book -- which is
        the whole point of the mode. Book locations therefore come from book_checks, not from
        book_sanity."""
        pt = self._ut_passthrough()
        if pt and "random_bundle" in pt:
            return bool(pt["random_bundle"])
        return (self.options.unlock_mode.value
                == self.options.unlock_mode.option_random_book_bundle)

    @property
    def bookcase_unlocks(self) -> int:
        """How bookcases open: progressive (0), whole section (1), or already open (2).

        The two individual unlock modes force "unlocked": series mode precollects the
        bookcases so its ~400 shared series items stay a flat depth-1 fill, and book mode
        is slow enough to generate already."""
        if self.individual or self.book_sanity:
            return self.options.bookcase_unlocks.option_unlocked
        return int(self._ut_opt("bookcase_unlocks", self.options.bookcase_unlocks))

    def _slow_to_generate(self) -> str:
        """Name the option shape that makes generation slow, or "" if this one is fine.

        Measured with the spoiler on (the default): individual_book_unlocks on the full
        goal is about 70s solo, and the paring step grows faster than the player count.
        The other big pools are not the problem -- individual series with booksanity is
        11s solo and 12s for three players -- because the cost follows the number of
        advancement items, and only this shape has 3072 of them."""
        if not self.book_sanity:
            return ""
        goal = self.options.goal
        if goal.value == goal.option_full:
            return "unlock_mode: individual_book_unlocks on goal: full"
        # A custom goal is the same shape once it keeps more books than a floor holds:
        # measured, 2354 to 3033 books timed out where the floors do not. Estimated the way
        # _custom_active_sections sizes the world, without its roll, so nothing here moves
        # the seed's random stream.
        if goal.value == goal.option_custom:
            floor_max = max(sum(s.volume_count for s in data.SECTIONS if s.floor == f) for f in (1, 2))
            kept = math.ceil(self.options.custom_goal_book_count.value
                             * (1 + self.options.spare_book_item_percent.value / 100))
            if kept > floor_max:
                return (f"unlock_mode: individual_book_unlocks on a custom goal of "
                        f"{self.options.custom_goal_book_count.value} books plus "
                        f"{self.options.spare_book_item_percent.value}% spare "
                        f"({kept} books, more than a floor holds)")
        return ""

    @property
    def distinct_bundles(self) -> bool:
        """Numbered Series Bundle items rather than copies of one name.

        A tracker re-gen of a seed made before this reads the old shape from slot_data,
        so both shapes stay buildable; new seeds always number their series bundles."""
        pt = self._ut_passthrough()
        if pt:
            return bool(pt.get("bundle_items", 0))
        return True

    @property
    def numbered_book_bundles(self) -> bool:
        """Book Bundle k items instead of copies of Progressive Book Bundle.

        Off by default: measured, numbering the book bundles costs about three times
        the generation time under count checks, where the series bundles cost nothing.
        So it is an option, and one the host has to allow. With row checks the fill
        needs the order fill_hook gives it; see there."""
        pt = self._ut_passthrough()
        if pt:
            return bool(pt.get("numbered_books", 0))
        return bool(self.options.numbered_book_bundles.value)

    def _series_group_req(self, k: int) -> tuple[str, int]:
        """The item and count that open the k-th group of series."""
        if self.distinct_bundles:
            return series_bundle_name(k), 1
        return ITEM_PROG_SERIES, k

    def _book_bundle_req(self, k: int) -> tuple[str, int]:
        """The item and count that open the k-th book bundle."""
        if self.numbered_book_bundles:
            return book_bundle_name(k), 1
        return ITEM_PROG_BUNDLE, k

    def _series_group_names(self, lo: int, hi: int) -> list[str]:
        """Item names that open groups lo..hi inclusive, in the current shape."""
        if self.distinct_bundles:
            return [series_bundle_name(k) for k in range(lo, hi + 1)]
        return [ITEM_PROG_SERIES] * max(0, hi - lo + 1)

    def _shelf_gate(self, sid: str, series_name: str) -> tuple[str, int]:
        """The item and count that open the bookcase holding one row.

        Every rule asks here rather than reaching for shelf_req directly, so the three
        bookcase modes differ in one place instead of in every access rule. Under "whole"
        a section is a single item, so a row's requirement collapses to one copy; under
        "unlocked" the requirement is zero, which state.has answers true for.
        """
        mode = self.bookcase_unlocks
        opt = self.options.bookcase_unlocks
        if mode == opt.option_whole:
            return section_unlock_name(sid), 1
        if mode == opt.option_unlocked:
            return shelf_unlock_name(sid), 0
        return shelf_unlock_name(sid), self.shelf_req[(sid, series_name)]

    def _section_gate(self, sec) -> tuple[str, int]:
        """The item and count that open a WHOLE section (its last bookcase included)."""
        mode = self.bookcase_unlocks
        opt = self.options.bookcase_unlocks
        if mode == opt.option_whole:
            return section_unlock_name(sec.id), 1
        if mode == opt.option_unlocked:
            return shelf_unlock_name(sec.id), 0
        return shelf_unlock_name(sec.id), sec.bookcase_count

    @property
    def check_by_series(self) -> bool:
        """check_mode=by_series: a completed row is the check. Any unlock mode."""
        pt = self._ut_passthrough()
        if pt:
            if "check_by_series" in pt:
                return bool(pt["check_by_series"])
            # A seed seeded before the check axis existed. Options hold DEFAULTS during a
            # tracker re-gen, not the player's yaml, so falling through to them would call
            # every pre-3.0.0 seed by_book and rebuild it with the wrong locations. Back
            # then the rule was simply: books check per book, everything else per row.
            return not bool(pt.get("book_sanity"))
        return (self.options.check_mode.value
                == self.options.check_mode.option_series)

    @property
    def check_by_count(self) -> bool:
        """check_mode=by_count: checks are cumulative book-count ticks. Any unlock mode."""
        pt = self._ut_passthrough()
        if pt:
            # Absent means the seed predates by_count, which nothing could have been.
            return bool(pt.get("check_by_count", 0))
        return (self.options.check_mode.value
                == self.options.check_mode.option_count)

    @property
    def count_ticks(self) -> list[int]:
        """The cumulative book counts this seed checks at, clamped to fit the pool.

        The interval is a preference: too fine and the ticks outnumber the bundles that
        have to fill them, so it widens until the pool fits, the same way the bundle size
        and the spare settings do.

        Settled once. Region creation reads it first, and the bundle size can still widen
        after that (numbered bundles settle theirs against the checks), which would move
        the ticks out from under the locations already built. A tracker re-gen takes the
        seed's list from slot_data outright: the interval it was asked for is not there,
        and the list is."""
        settled = getattr(self, "_count_ticks_settled", None)
        if settled is not None:
            return settled
        pt = self._ut_passthrough()
        if pt and pt.get("count_ticks"):
            self._count_ticks_settled = [int(n) for n in pt["count_ticks"]]
            return self._count_ticks_settled
        total = sum(s.volume_count for s in self.active_sections)
        step = max(1, self._ut_opt("check_interval", self.options.check_interval))
        per = getattr(self, "books_per_bundle_effective", None) or max(
            1, self._ut_opt("books_per_bundle", self.options.books_per_bundle))
        asked_step, asked_per = step, per

        # There has to be at least one tick per item the pool will hold, or the seed has
        # more items than checks. A wide interval is the failure case here, not a narrow
        # one, so this clamps the interval DOWN until the ticks can hold the pool.
        #
        # How many items that is depends on the UNLOCK mode, which this used to ignore: it
        # always estimated the bundle pool, so a seed unlocking one item per series asked
        # for a few dozen ticks to hold a few hundred items and overshot.
        n_series = sum(len(sec.series) for sec in self.active_sections)
        if self.individual:
            unlocks = n_series
        elif self.random_bundle:
            unlocks = math.ceil(total / per)
        elif self.book_sanity:
            unlocks = total
        else:
            unlocks = math.ceil(n_series / max(1, self._ut_opt(
                "series_per_unlock", self.options.series_per_unlock)))
        # Bookcases share the pool too, unless they all start open.
        if self.bookcase_unlocks != self.options.bookcase_unlocks.option_unlocked:
            unlocks += sum(
                q for nm, q in ITEM_QUANTITIES.items()
                if nm.startswith("Progressive Shelf Unlock (")
                and nm[nm.index("(") + 1:-1] in self.active_section_ids)
        pool_other = (sum(self._optional_quantities().values())
                      + len(_MAJOR_MAGIC_NAMES) * 10)
        # The ticks are not the only room: a count seed also has its level-ups, section
        # and floor completions and chests, and items sit there too. Counting them is
        # what lets a requested interval stand; counting the ticks alone narrowed nearly
        # every count seed (a floor-1 series seed at 10 landed on 8).
        others = (sum(1 for x in data.XP_CURVE if x <= self.max_reachable_rows)
                  + len(self.active_sections)
                  + len({s.floor for s in self.active_sections})
                  + len(_chest_locations))
        chain = self.random_bundle or (not (self.individual or self.book_sanity)
                                       and not self.distinct_bundles)
        # Numbered series bundles need no chain slack from the default start, but a short start
        # leaves the first rungs with little to reach: at 5 or 6 starting series a check every
        # 15 books failed 10-20% of seeds on the full goal, every 12 or 10 none of 20.
        thin_start = (not chain and not (self.individual or self.book_sanity)
                      and self._ut_opt("starting_series_count", self.options.starting_series_count) < 10)

        def ticks_needed(n_unlocks: int) -> int:
            room = max(1, n_unlocks + pool_other - others + 6)
            # Fitting the pool is not enough when the unlocks are a chain. Every rung of
            # the ladder needs series (or bundles) AND their bookcases, so the chain of
            # paired items is deep, and a deep chain against a ladder with no slack
            # deadlocks the fill: the early links end up with no reachable rung left to
            # sit on. Measured on the full goal at series_per_unlock 3 and 4, seeds fail
            # below about 2.1 ticks per chain item and pass from 2.5; bundles at 8 per
            # item failed 7 of 20 at 1.4. Numbered bundles are specific items, not an
            # ordered chain, and measured 10/10 at series_per_unlock 3 without slack.
            if chain:
                return max(room, math.ceil(n_unlocks * 2.5))
            return max(room, math.ceil(n_unlocks * 1.75)) if thin_start else room

        # Under book bundles the unlock count moves with the bundle size; the bookcases
        # are the part that does not.
        case_items = unlocks - math.ceil(total / per) if self.random_bundle else 0
        widen = (self.random_bundle and self.check_by_count
                 and self.options.count_bundle_preference.value == self.options.count_bundle_preference.option_widen_bundle
                 and not self._ut_passthrough())
        if widen:
            # The interval keeps its value; the bundle grows until the ticks it leaves
            # can hold the chain. Settled here so every later reader sees one size.
            want_ticks = max(1, total // step)
            while per < total and ticks_needed(math.ceil(total / per) + case_items) > want_ticks:
                per += 1
            if per != asked_per:
                self.books_per_bundle_effective = per
                unlocks = math.ceil(total / per) + case_items
                print(f"[Librarian - '{self.player_name}'] check_interval {step} with "
                      f"books_per_bundle {asked_per} would need "
                      f"{ticks_needed(math.ceil(total / asked_per) + case_items)} checks; "
                      f"count_bundle_preference keeps the interval, so bundles hold {per} books.")
        need = ticks_needed(unlocks)
        step = min(step, max(1, total // max(1, need)))
        if step != asked_step and not self._ut_passthrough() and not getattr(self, "_interval_logged", False):
            self._interval_logged = True
            print(f"[Librarian - '{self.player_name}'] check_interval {asked_step} needs at most "
                  f"{total // need} between checks here ({need} checks to hold the "
                  f"{'chain' if chain and math.ceil(unlocks * 2.5) >= need else 'items'}); using {step}.")
        self._count_ticks_settled = list(range(step, total + 1, step))
        return self._count_ticks_settled

    @property
    def book_checks(self) -> bool:
        """Does this seed check per BOOK? That is the check axis alone, whatever unlocks.

        booksanity reaches this the same way every other unlock mode does: it is only ever
        paired with by_book, because 3072 book items cannot fit into any smaller set of
        checks. generate_early rejects the other two pairings outright."""
        return not self.check_by_series and not self.check_by_count

    @property
    def individual(self) -> bool:
        """True when unlock_mode == individual_series_unlocks (each series its own
        item). UT-aware: reads the passthrough int fill_slot_data emits."""
        pt = self._ut_passthrough()
        if pt and "individual_series_items" in pt:
            return bool(pt["individual_series_items"])
        return (self.options.unlock_mode.value
                == self.options.unlock_mode.option_individual_series_unlocks)

    @property
    def active_books(self) -> list[tuple[int, int, str, str]]:
        """(asset_idx, chapter, section_id, series_name) for every book in the
        active-goal sections, in data.ALL_BOOKS order."""
        active = self.active_section_ids
        return [b for b in data.ALL_BOOKS if b[2] in active]

    @property
    def max_reachable_books(self) -> int:
        """Total books in the active-goal scope. Drives the book-completion filter and
        a booksanity custom goal -- NOT the level-up filter, which is row-counted like
        XP_CURVE and uses max_reachable_rows in every mode."""
        return sum(s.volume_count for s in self.active_sections)

    def _levels_kept(self, max_reachable: int) -> int:
        """How many player levels are reachable given `max_reachable` rows/books
        (how many XP_CURVE thresholds fit). Single source of truth for BOTH the
        Major Magic pool size (create_items) and the goal's magic requirement
        (set_rules), so they cannot drift.

        ALWAYS pass ROWS, in every mode. XP_CURVE counts rows finished, and levels are
        earned by finishing rows whether or not books are the items. This used to say
        "books for book_sanity", and passing 3072 where 400 was meant kept the full magic
        pool and put every level in logic at once. At the full goal this is
        MAX_PLAYER_LEVEL (45); it self-limits for floor/custom goals."""
        return sum(1 for idx in range(data.MAX_PLAYER_LEVEL)
                   if data.XP_CURVE[idx] <= max_reachable)


    # ------------------------------------------------------------------
    # Universal Tracker integration
    # ------------------------------------------------------------------

    # Lets UT generate this world without a YAML; the slot_data passthrough
    # carries everything needed to reconstruct the seed's state.
    ut_can_gen_without_yaml = True

    def _ut_opt(self, key: str, option):
        """Read an option the way generation saw it, not the way this run was configured.

        Under a Universal Tracker re-gen the options object holds DEFAULTS -- the player's
        yaml is not replayed -- so anything derived from options silently describes a
        different seed than the one being tracked. slot_data carries the real values, so
        prefer those whenever a passthrough is present.
        """
        pt = self._ut_passthrough()
        if pt and key in pt:
            try:
                return int(pt[key])
            except (TypeError, ValueError):
                pass
        return option.value

    def _ut_passthrough(self) -> dict:
        """Return the re_gen_passthrough dict for this game (or {} if not
        in UT regen mode). Centralised so callers don't repeat the lookup."""
        return getattr(self.multiworld, "re_gen_passthrough", {}).get(
            "Librarian Tidy Up the Arcane Library", {}
        )

    def interpret_slot_data(self, slot_data: dict) -> dict:
        """UT hook. UT invokes this with server slot_data after its first
        (defaults-only) generation. Returning a dict triggers UT to
        regenerate the world with that dict stored in
        ``multiworld.re_gen_passthrough[<game name>]`` — generate_early
        below reads it and rebuilds state to match the real seed."""
        return slot_data

    # ------------------------------------------------------------------
    # generate_early — per-seed orderings + starting state
    # ------------------------------------------------------------------

    def generate_early(self) -> None:
        rng = self.random
        self._validate_modes()
        for _kind, _w in self.options.trap_weights.value.items():
            if _w > 0 and _kind not in TRAPS_BUILT:
                raise OptionError(
                    f"Librarian - '{self.player_name}': trap_weights {_kind} is not available "
                    f"yet. Set it to 0.")
        # How many books each series unlock is worth. Series hold 3, 5 or 10 volumes, so a
        # book count cannot be derived from a row count -- collect/remove carries this sum
        # the same way it carries the row count.
        self._series_item_volumes = {
            series_unlock_item_name(ser.name): ser.volumes
            for sec in self.active_sections for ser in sec.series
        }
        # Cache the mode flag (a property reading options/passthrough) as a plain
        # bool -- the collect/remove hot path checks it constantly.
        self._is_book_sanity = self.book_sanity

        # local_filler is applied in post_fill (_bring_filler_home), NOT via
        # options.local_items: local_items lets AP's greedy remaining_fill strand
        # it on an all-tight multiworld.

        # UT regen path: reconstruct the seed's state from slot_data
        # (stored in re_gen_passthrough by interpret_slot_data) rather
        # than randomizing. Without this, UT's reachability info wouldn't
        # match the actual seed.
        pt = self._ut_passthrough()
        if pt:
            self.starting_section = pt.get("starting_section", "")
            self.starting_section_b = pt.get("starting_section_b", None)
            self.starting_series = list(pt.get("starting_series", []))
            self.series_order = list(pt.get("series_order", []))
            self.shelf_order = {sid: list(v) for sid, v in pt.get("shelf_order", {}).items()}
            CELLS_PER_CASE = 4
            for section in self.active_sections:
                self.shelf_req.update(_compute_shelf_req(section, CELLS_PER_CASE))
            per_unlock = pt.get("series_per_unlock", self.options.series_per_unlock.value)
            self.series_req = {
                name: math.ceil((i + 1) / per_unlock)
                for i, name in enumerate(self.series_order)
            }
            self.starting_book_names = list(pt.get("starting_books", []))
            self.book_order = list(pt.get("book_order", []))
            return

        # Use active_sections (filtered by goal) so floor goals stay
        # entirely within the chosen floor.
        active = self.active_sections

        # 1. Pick two random starting sections (different from each other
        #    when active scope allows). Each gets one precollected shelf
        #    unlock — opening the first bookcase of each at sphere 0.
        #    Two distinct sections (vs two bookcases in one) is what gives
        #    sphere-1 fill flexibility: AP can route progression through
        #    items gating either section's rows.
        section_ids = [s.id for s in active]
        rng.shuffle(section_ids)
        self.starting_section = section_ids[0]
        self.starting_section_b = section_ids[1] if len(section_ids) >= 2 else None

        # 2. Per-section bookcase order — ordinal for now; can randomize later.
        for section in active:
            self.shelf_order[section.id] = list(range(section.bookcase_count))

        # 3. shelf_req must come BEFORE the starting-series guarantee — we
        # use it to identify which series live in the first VISIBLE case
        # (Lua sorts cases by vol-tier ascending; shelf_req=1 ⇔ smallest
        # unlocked case). Mixed-vol sections like 1M (2×4x5 + 3×plain) have
        # smaller-vol cases unlock first, so a 10-vol series in 1M needs ≥3
        # unlocks before reachable. Lua side mirrors this ordering.
        CELLS_PER_CASE = 4  # standard BookCase capacity (4 series per case)
        for section in active:
            self.shelf_req.update(_compute_shelf_req(section, CELLS_PER_CASE))

        # 4. Build series order with one guaranteed series in each starting
        # section's first bookcase — so the player can complete a row in
        # each starting section before any AP item arrives (two distinct
        # sphere-0 paths). shelf_req must == 1 so the single precollected
        # shelf unlock per section makes them placeable.
        starting_count = self.options.starting_series_count.value

        def _guarantee_for_section(sid: str | None) -> str | None:
            if sid is None:
                return None
            sec_obj = data.SECTIONS_BY_ID[sid]
            reachable = [
                s.name for s in sec_obj.series
                if self.shelf_req[(sid, s.name)] == 1
            ]
            if not reachable:
                # Defensive fallback: pick any series in the section.
                reachable = [s.name for s in sec_obj.series]
            return rng.choice(reachable) if reachable else None

        guaranteed: list[str] = []
        primary_pick = _guarantee_for_section(self.starting_section)
        if primary_pick and len(guaranteed) < starting_count:
            guaranteed.append(primary_pick)
        secondary_pick = _guarantee_for_section(self.starting_section_b)
        if (secondary_pick
                and secondary_pick not in guaranteed
                and len(guaranteed) < starting_count):
            guaranteed.append(secondary_pick)

        all_series = [s.name for sec in active for s in sec.series]
        guaranteed_set = set(guaranteed)
        other_pool = [n for n in all_series if n not in guaranteed_set]
        rng.shuffle(other_pool)

        # Fill remaining starting slots from the shuffled non-guaranteed pool,
        # then mix guaranteed entries in at random positions.
        non_guaranteed_count = max(0, starting_count - len(guaranteed))
        starting = other_pool[:non_guaranteed_count] + guaranteed
        rng.shuffle(starting)
        rest = other_pool[non_guaranteed_count:]

        self.starting_series = starting
        self.series_order = starting + rest

        # 5. series_req depends on series_order, so it goes last.
        per_unlock = self.options.series_per_unlock.value
        self.series_req = {
            name: math.ceil((i + 1) / per_unlock)
            for i, name in enumerate(self.series_order)
        }

        # 6. BookSanity: precollect a random set of INDIVIDUAL books. The count is
        # the sum of starting_series_count rolled series sizes (3/5/10 each), so
        # e.g. 5 -> 15-50 random books. Independent of starting_series (the
        # whole-series concept the other modes use); every bookcase is open, so any
        # held book is a reachable sphere-0 check. Rolled last so it doesn't shift
        # the earlier per-seed RNG. Sent in slot_data for UT reconstruction.
        # random_book_bundle: the order bundles hand books out in. Seeded, so it must ride
        # slot_data for the client and for a tracker re-gen -- there is no way to re-derive it.
        self.book_order = []
        if self.random_bundle:
            shuffled = [(sid, book_item_name(name, ch))
                        for (_ai, ch, sid, name) in self.active_books]
            rng.shuffle(shuffled)
            # Lead with the sections that start open. Bundles draw library-wide, so an
            # unbiased order spends the first bundles on books scattered across sections
            # the player cannot open yet: sphere 0 ends up with nowhere to put anything
            # and the fill has no reachable spot for its first item. Everything after the
            # opening stretch stays in shuffled order, so the mode is still library-wide.
            # With every bookcase open from the start, any book is shelvable at once, so
            # the order stays a plain library-wide shuffle.
            if self.bookcase_unlocks == self.options.bookcase_unlocks.option_unlocked:
                start = set()
            else:
                start = {self.starting_section, self.starting_section_b} - {None}
            self.book_order = ([b for sid, b in shuffled if sid in start]
                               + [b for sid, b in shuffled if sid not in start])
            if self.check_by_series:
                self.book_order = self._spread_series_completions(rng, start)

        self.starting_book_names = []
        if self.book_sanity:
            n_books = sum(rng.choice((3, 5, 10))
                          for _ in range(self.options.starting_series_count.value))
            all_books = [book_item_name(name, ch)
                         for (_ai, ch, _sid, name) in self.active_books]
            rng.shuffle(all_books)
            self.starting_book_names = all_books[:min(n_books, len(all_books))]

    def _spread_series_completions(self, rng, start_sections) -> list[str]:
        """Bundle order for bundle+series: series finish at a steady rate.

        A row check needs every volume of its series, so under bundles a row opens when
        its LAST volume arrives. In a plain shuffle the last of 3 to 10 volumes sits near
        the end for almost every series, so almost every row needs almost every bundle and
        the fill has nowhere to put the first two hundred items. This keeps each bundle
        library-wide but schedules the closing volume of each series at an even spacing
        through the order, with its other volumes anywhere before it: the k-th row opens
        around the k-th share of the bundles, the shape the progressive chain already has.
        Starting sections' series go first so sphere 0 has rows to open."""
        series = [(sec.id, ser) for sec in self.active_sections for ser in sec.series]
        rng.shuffle(series)
        series.sort(key=lambda t: t[0] not in start_sections)   # stable: keeps the shuffle
        n_books = sum(ser.volumes for _sid, ser in series)
        order: list = [None] * n_books
        free = list(range(n_books))          # free slot indices, ascending
        n_series = len(series)
        for i, (_sid, ser) in enumerate(series):
            close_at = min(n_books - 1, int((i + 1) * n_books / n_series) - 1)
            # closing volume at the nearest free slot at or before its scheduled point
            # (or the first free one after, if the run-up is already full)
            k = _bisect_right(free, close_at) - 1
            if k < 0:
                k = 0
            close_slot = free.pop(k)
            vols = list(range(ser.volumes))
            rng.shuffle(vols)
            order[close_slot] = book_item_name(ser.name, vols[0])
            for ch in vols[1:]:
                # Fungible: anywhere earlier, an uneven spread keeps the bundles mixed.
                # Numbered: the slots just before, so a row spans at most two adjacent
                # bundles; scattered ones strand the reverse fill (see fill_hook).
                upto = _bisect_right(free, close_slot)
                if upto <= 0:
                    j = 0
                elif self.numbered_book_bundles:
                    j = upto - 1
                else:
                    j = rng.randrange(upto)
                order[free.pop(j)] = book_item_name(ser.name, ch)
        assert None not in order
        return order

    def _keep_row_completions(self) -> bool:
        """Whether to create the 72 'Complete N Rows' checks this seed.

        They are only needed as fill-routing surface for the deepest series chain
        (grouped mode, series_per_unlock <= 3). Every looser config generates fine
        without them, so we drop all 72 (fewer filler items) except for the P<=3
        deep-chain opt-in.

        Only a seed whose checks ARE rows has them: the by-book and by-count layouts
        build a different set of locations entirely, and asking for a row milestone there
        looked one up that was never created."""
        if not self.check_by_series or self.individual:
            return False
        # Read through slot_data: a tracker re-gen holds the option's default (5), and
        # reading that dropped these checks from the tracker's copy of a P=3 seed.
        return self._ut_opt("series_per_unlock", self.options.series_per_unlock) <= 3

    # ------------------------------------------------------------------
    # create_regions — Menu → Library → 31 section regions
    # ------------------------------------------------------------------

    def _validate_modes(self) -> None:
        """Settle the option shapes that cannot generate as asked.

        Pairings that cannot be filled are switched to the check mode that can hold them
        and say so, the way the interval and the bundle size already adjust; a YAML should
        generate rather than bounce for a pairing the seed can settle itself. Only two
        things still refuse: a pool no goal can hold, and a shape the host has not allowed.

        A UT re-gen reads its shape from slot_data, which by definition already generated,
        so it is not re-validated."""
        if self._ut_passthrough():
            return
        # Shapes that are slow to generate are the host's call, not the player's: the
        # spoiler's playthrough paring grows faster than linearly in advancement items,
        # and every player in the lobby waits on it. The gate lives in host.yaml under
        # librarian_options, so a host who is fine with the wait can lift it.
        if self.options.spare_book_item_percent.value > 20:
            if self.options.goal.value != self.options.goal.option_custom:
                # Full and floor goals only add spare copies out of free filler, capped
                # anyway; past 20% would mean doubling every bundle, so hold it there.
                print(f"[Librarian - '{self.player_name}'] spare_book_item_percent "
                      f"{self.options.spare_book_item_percent.value} is only allowed on goal: "
                      f"custom; using 20.")
                self.options.spare_book_item_percent.value = 20
            elif not getattr(self.settings, "allow_high_spare_book_percent", False):
                raise OptionError(
                    f"[Librarian - '{self.player_name}'] spare_book_item_percent above 20 is "
                    f"off by default. The host can allow it by setting "
                    f"librarian_options: allow_high_spare_book_percent: true in host.yaml, "
                    f"or lower it to 20 or less."
                )
        if (self.random_bundle and self.options.numbered_book_bundles.value
                and not getattr(self.settings, "allow_numbered_book_bundles", False)):
            raise OptionError(
                f"[Librarian - '{self.player_name}'] numbered_book_bundles makes generation "
                f"slow and is off by default. The host can allow it by setting "
                f"librarian_options: allow_numbered_book_bundles: true in host.yaml, or "
                f"turn the option off: the tracker still says which bundle holds a book."
            )
        if (self._slow_to_generate()
                and not getattr(self.settings, "allow_individual_book_unlocks", False)):
            raise OptionError(
                f"[Librarian - '{self.player_name}'] {self._slow_to_generate()} is slow to "
                f"generate and is off by default. The host can allow it by setting "
                f"librarian_options: allow_individual_book_unlocks: true in host.yaml. "
                f"Otherwise pick a floor goal, a custom goal of at most a floor's books, or a "
                f"different unlock mode."
            )
        # Every book its own item cannot sit in row checks: ~3072 items do not go into
        # ~400 rows. That one pairing settles to booksanity, the check mode built for
        # book-shaped unlocks; the count ladder routes them with ticks of its own.
        opt = self.options.check_mode
        if self.book_sanity and self.check_by_series:
            print(f"[Librarian - '{self.player_name}'] unlock_mode: individual_book_unlocks "
                  f"gives every book its own item, and ~3072 items cannot sit in ~400 row "
                  f"checks; using check_mode: booksanity instead of series.")
            opt.value = opt.option_booksanity
        # The count ladder with a deep series chain. Every rung needs series and their
        # bookcases together, and at series_per_unlock 3 or 4 on the full library the fill
        # deadlocks on a share of seeds however dense the ladder is made (measured: 4/50 at
        # 2.5 ticks per chain item, 2/50 at 3), while 5 is 50 for 50. So count mode reads
        # the option as "at least 5": the seed adjusts, the way it adjusts the interval
        # and the bundle size, and the option's text says so. Done here, before anything
        # derives from the value, so slot_data and the tracker see the clamped number.
        if (self.check_by_count and self.options.series_per_unlock.value < 5
                and not self.distinct_bundles):
            print(f"[Librarian - '{self.player_name}'] check_mode: count needs "
                  f"series_per_unlock of at least 5; using 5 instead of "
                  f"{self.options.series_per_unlock.value}.")
            self.options.series_per_unlock.value = 5

    def create_regions(self) -> None:
        menu = LibrarianRegion("Menu", self.player, self.multiworld)
        library = LibrarianRegion("Library", self.player, self.multiworld)
        self.multiworld.regions.extend([menu, library])
        menu.connect(library, "Enter Library")

        active_ids = self.active_section_ids

        if self.check_by_count:
            self._create_regions_count(library)
            return
        if self.book_checks:
            self._create_regions_book(library)
            return
        deferred_rows: list = []

        # Per-section regions — only for active sections (floor goals
        # exclude the other floor entirely from the location pool).
        for section in self.active_sections:
            region = LibrarianRegion(f"Section {section.id}", self.player, self.multiworld)
            self.multiworld.regions.append(region)
            library.connect(region, f"Open Section {section.id}")

            # Row locations for this section. Under grouped unlocks a row sits in the
            # region of the bundle that opens its series, so the path to it names the
            # bundle; the bookcase gate stays on the location itself.
            for series in section.series:
                if self.random_bundle:
                    deferred_rows.append((section, series))
                    continue
                loc_name = f"Shelf: {section.id} - {data.display_name(series.name)}"
                home = (self._bundle_region(library, "Series Bundle",
                                            self.series_req[series.name])
                        if self._grouped_series else region)
                loc = LibrarianLocation(
                    self.player, loc_name,
                    self.location_name_to_id.get(loc_name), home,
                )
                home.locations.append(loc)

            # Section completion location
            sec_name = section_completion_name(section.id)
            sec_loc = LibrarianLocation(
                self.player, sec_name,
                self.location_name_to_id.get(sec_name), region,
            )
            region.locations.append(sec_loc)

        # Floor completions: only include the floor(s) covered by the goal.
        active_floors = {s.floor for s in self.active_sections}
        active_floor_locs = [
            loc for loc in _floor_locations
            if (loc.name == "Floor 1 Complete" and 1 in active_floors)
            or (loc.name == "Floor 2 Complete" and 2 in active_floors)
        ]

        # Level-ups: drop any whose XP_CURVE threshold exceeds what the
        # active pool can reach. (Floor goals cap rows < 400; an unreachable
        # location fails AP's accessibility check during generation.)
        max_rows = self.max_reachable_rows
        active_levelup_locs = [
            loc for idx, loc in enumerate(_levelup_locations)
            if data.XP_CURVE[idx] <= max_rows
        ]

        # Row-completion count milestones: each fires when the player has
        # correctly completed N total rows. Filter by max_rows the same
        # way level-ups do — a milestone of "Complete 300 Rows" is
        # unreachable if the seed only has 200 rows in scope.
        active_row_completion_locs = [
            loc for idx, loc in enumerate(_row_completion_locations)
            if ROW_COMPLETION_THRESHOLDS[idx] <= max_rows
        ] if self._keep_row_completions() else []

        # Library-attached: floor completions, level-ups, chest openings,
        # milestones, row-completion milestones.
        for category in (active_floor_locs, active_levelup_locs,
                         _chest_locations, active_row_completion_locs):
            for loc_data in category:
                loc = LibrarianLocation(
                    self.player, loc_data.name,
                    self.location_name_to_id.get(loc_data.name), library,
                )
                library.locations.append(loc)

        # Goal event location (no AP id; carries the Victory event item)
        goal_loc = LibrarianLocation(self.player, GOAL_LOCATION_NAME, None, library)
        library.locations.append(goal_loc)

        if deferred_rows:
            # A row opens on its closing volume, so it lives in that bundle's region.
            have = sum(len(r.locations) for r in self.multiworld.regions
                       if r.player == self.player)
            per = self._settle_bundle_size(have + len(deferred_rows) - 1)
            need_at = {name: (idx // per) + 1 for idx, name in enumerate(self.book_order)}
            for section, series in deferred_rows:
                k = max(need_at.get(book_item_name(series.name, ch), 1)
                        for ch in range(series.volumes))
                home = self._bundle_region(library, "Book Bundle", k)
                loc_name = f"Shelf: {section.id} - {data.display_name(series.name)}"
                home.locations.append(LibrarianLocation(
                    self.player, loc_name,
                    self.location_name_to_id.get(loc_name), home))
        goal_loc.place_locked_item(LibrarianItem(
            VICTORY_ITEM_NAME, ItemClassification.progression, None, self.player
        ))

    @property
    def _grouped_series(self) -> bool:
        """The grouped series path: not individual series, not bundles, not books."""
        return not (self.individual or self.random_bundle or self.book_sanity)

    def _bundle_region(self, library, kind: str, k: int):
        """The region for bundle k of the given kind, made on first use.

        Entered from the library through "Open <kind> k"; set_rules puts the bundle
        requirement on that entrance. Tracker paths then read "... > Series Bundle 4 >
        Shelf: 2L - ...", which is the answer to "which unlock has this book in it"."""
        cache = self.__dict__.setdefault("_bundle_regions", {})
        key = (kind, k)
        region = cache.get(key)
        if region is None:
            region = LibrarianRegion(f"{kind} {k}", self.player, self.multiworld)
            self.multiworld.regions.append(region)
            library.connect(region, f"Open {kind} {k}")
            cache[key] = region
        return region

    def _create_regions_count(self, library) -> None:
        """check_mode=by_count layout: no per-book or per-row checks, just the cumulative
        ticks plus the usual section/floor/level/chest meta.

        Every tick name is predefined in Locations.py, so a seed creates only the multiples
        of its own interval and leaves the rest of the band unused."""
        mw = self.multiworld
        for n in self.count_ticks:
            name = f"Shelved {n} Books"
            library.locations.append(LibrarianLocation(
                self.player, name, self.location_name_to_id.get(name), library))

        for section in self.active_sections:
            region = LibrarianRegion(f"Section {section.id}", self.player, mw)
            mw.regions.append(region)
            library.connect(region, f"Open Section {section.id}")
            sec_name = section_completion_name(section.id)
            region.locations.append(LibrarianLocation(
                self.player, sec_name,
                self.location_name_to_id.get(sec_name), region))

        active_floors = {s.floor for s in self.active_sections}
        max_rows = self.max_reachable_rows
        for category in (
            [loc for loc in _floor_locations
             if (loc.name == "Floor 1 Complete" and 1 in active_floors)
             or (loc.name == "Floor 2 Complete" and 2 in active_floors)],
            [loc for idx, loc in enumerate(_levelup_locations)
             if data.XP_CURVE[idx] <= max_rows],
            _chest_locations,
        ):
            for loc_data in category:
                library.locations.append(LibrarianLocation(
                    self.player, loc_data.name,
                    self.location_name_to_id.get(loc_data.name), library))

        goal_loc = LibrarianLocation(self.player, GOAL_LOCATION_NAME, None, library)
        library.locations.append(goal_loc)
        goal_loc.place_locked_item(LibrarianItem(
            VICTORY_ITEM_NAME, ItemClassification.progression, None, self.player))

    def _create_regions_book(self, library) -> None:
        """BookSanity region layout: one BOOK location per volume (gated on its
        own book item), plus section/floor/level-up/chest/book-completion and
        the goal. Mirrors create_regions but at book granularity.

        Under bundles the books go last, into "Book Bundle k" regions: the bundle size
        is settled against the location count, which has to exist first."""
        mw = self.multiworld
        max_books = self.max_reachable_books
        deferred_books: list = []

        for section in self.active_sections:
            region = LibrarianRegion(f"Section {section.id}", self.player, mw)
            mw.regions.append(region)
            library.connect(region, f"Open Section {section.id}")
            for series in section.series:
                if self.random_bundle:
                    deferred_books.append((section, series))
                    continue
                # Grouped unlocks: the bundle's region, so the path names the bundle.
                home = (self._bundle_region(library, "Series Bundle",
                                            self.series_req[series.name])
                        if self._grouped_series else region)
                for chapter in range(series.volumes):
                    loc_name = _book_name(section.id, series.name, chapter)
                    home.locations.append(LibrarianLocation(
                        self.player, loc_name,
                        self.location_name_to_id.get(loc_name), home))
            sec_name = section_completion_name(section.id)
            region.locations.append(LibrarianLocation(
                self.player, sec_name,
                self.location_name_to_id.get(sec_name), region))

        active_floors = {s.floor for s in self.active_sections}
        active_floor_locs = [
            loc for loc in _floor_locations
            if (loc.name == "Floor 1 Complete" and 1 in active_floors)
            or (loc.name == "Floor 2 Complete" and 2 in active_floors)
        ]
        # Levels count ROWS, like every set_rules path filters them; the book count here
        # created levels past the seed's rows that no rule ever gated.
        max_rows = self.max_reachable_rows
        active_levelup_locs = [
            loc for idx, loc in enumerate(_levelup_locations)
            if data.XP_CURVE[idx] <= max_rows
        ]
        active_book_completion_locs = [
            loc for idx, loc in enumerate(_book_completion_locations)
            if BOOK_COMPLETION_THRESHOLDS[idx] <= max_books
        ]
        for category in (active_floor_locs, active_levelup_locs,
                         _chest_locations, active_book_completion_locs):
            for loc_data in category:
                library.locations.append(LibrarianLocation(
                    self.player, loc_data.name,
                    self.location_name_to_id.get(loc_data.name), library))

        goal_loc = LibrarianLocation(self.player, GOAL_LOCATION_NAME, None, library)
        library.locations.append(goal_loc)

        if deferred_books:
            n_books = sum(ser.volumes for _sec, ser in deferred_books)
            have = sum(len(r.locations) for r in mw.regions if r.player == self.player)
            per = self._settle_bundle_size(have + n_books - 1)
            need_at = {name: (idx // per) + 1 for idx, name in enumerate(self.book_order)}
            for section, series in deferred_books:
                for chapter in range(series.volumes):
                    k = need_at.get(book_item_name(series.name, chapter), 1)
                    home = self._bundle_region(library, "Book Bundle", k)
                    loc_name = _book_name(section.id, series.name, chapter)
                    home.locations.append(LibrarianLocation(
                        self.player, loc_name,
                        self.location_name_to_id.get(loc_name), home))
        goal_loc.place_locked_item(LibrarianItem(
            VICTORY_ITEM_NAME, ItemClassification.progression, None, self.player
        ))

    # ------------------------------------------------------------------
    # create_items — pool sized to fit real-locations, with precollect
    # ------------------------------------------------------------------

    def create_items(self) -> None:
        self._create_items_pool()
        self._convert_traps()

    def _convert_traps(self) -> None:
        """Turn trap_percentage of this player's filler into traps, drawn by trap_weights.

        Runs on the finished pool, after every mode's builder has padded it with filler, so it
        cannot disturb the overshoot guards or any count the logic reads. Traps are the trap
        classification and never progression."""
        pct = self.options.trap_percentage.value
        weights = {k: int(v) for k, v in self.options.trap_weights.value.items()
                   if int(v) > 0}
        if pct <= 0 or not weights:
            return
        skills = list(self.enabled_skills)
        if not skills:
            weights.pop("Fatigue", None)
        if not weights:
            return
        kinds = sorted(weights)
        pool = self.multiworld.itempool
        filler_idx = [i for i, it in enumerate(pool)
                      if it.player == self.player
                      and it.classification == ItemClassification.filler]
        n = min(len(filler_idx), round(len(filler_idx) * pct / 100))
        if n <= 0:
            return
        picks = self.random.sample(filler_idx, n)
        kind_picks = self.random.choices(kinds, weights=[weights[k] for k in kinds], k=n)
        for i, kind in zip(picks, kind_picks):
            name = (f"{self.random.choice(skills)} Fatigue Trap" if kind == "Fatigue"
                    else f"{kind} Trap")
            pool[i] = self.create_item(name)
        print(f"[Librarian - '{self.player_name}'] {n} of {len(filler_idx)} filler items "
              f"became traps.")

    def _create_items_pool(self) -> None:
        if self.random_bundle:
            self._create_items_bundle()
            return
        if self.book_sanity:
            self._create_items_book()
            return

        # Compute the location target from the actual regions we created
        # (which honours active_sections), not the static total.
        target = sum(len(r.locations) for r in self.multiworld.regions
                     if r.player == self.player)
        # Subtract the goal event-location (no AP item, no pool slot).
        target -= 1

        active_ids = self.active_section_ids
        active_series_count = sum(len(s.series) for s in self.active_sections)
        per_unlock = self._ut_opt("series_per_unlock", self.options.series_per_unlock)

        # Precollect: one shelf unlock for each of the two starting sections
        # + N starting-series worth of Progressive Series Unlock items.
        #
        # Two DIFFERENT sections (vs two bookcases in one section) is what
        # broadens sphere-1 fill flexibility — AP fill can route progression
        # through items that gate either section's rows. Multiple bookcases
        # in one section all gate behind the same shelf-unlock chain.
        starting_count = self._ut_opt("starting_series_count",
                                      self.options.starting_series_count)
        starting_unlock_count = math.ceil(starting_count / per_unlock)

        # unlock_mode == individual_series_unlocks: every series is its own item.
        individual = self.individual

        precollect_names: list[str] = []
        if individual:
            # Individual mode starts with every bookcase open. Precollecting all
            # shelf unlocks collapses each row rule from `has(shelf, n) AND
            # has(series, 1)` down to `has(series, 1)`, so rows become depth-1 and
            # the shared cross-player fill of the series stays flat instead of
            # swap-storming on the shelf co-requirement (its `has(shelf, n)` term
            # flips false mid-fill as shared shelf copies get placed elsewhere).
            # It also frees the shelf slots into filler; the count-gated locations
            # are kept off the progression fill by an item-rule ban (set_rules) and
            # back-filled with filler + useful, so ~all series circulate cross-world.
            for _name, _qty in ITEM_QUANTITIES.items():
                if _name.startswith("Progressive Shelf Unlock ("):
                    _sid = _name[len("Progressive Shelf Unlock ("):-1]
                    if _sid in active_ids:
                        precollect_names.extend([_name] * _qty)
            precollect_names.extend(
                series_unlock_item_name(s) for s in self.starting_series)
        elif self.bookcase_unlocks == self.options.bookcase_unlocks.option_unlocked:
            # Every bookcase open from the start: precollect the lot and keep them out of
            # the pool, where they would only be dead copies taking filler slots.
            for _name, _qty in ITEM_QUANTITIES.items():
                if _name.startswith("Progressive Shelf Unlock ("):
                    _sid = _name[len("Progressive Shelf Unlock ("):-1]
                    if _sid in active_ids:
                        precollect_names.extend([_name] * _qty)
            precollect_names.extend(self._series_group_names(1, starting_unlock_count))
        else:
            # One opened section to start, whichever item shape opens it.
            precollect_names.append(self._section_gate(
                next(s for s in self.active_sections if s.id == self.starting_section))[0])
            if self.starting_section_b is not None:
                precollect_names.append(self._section_gate(
                    next(s for s in self.active_sections
                         if s.id == self.starting_section_b))[0])
            precollect_names.extend(self._series_group_names(1, starting_unlock_count))

        for name in precollect_names:
            self.multiworld.push_precollected(self.create_item(name))

        # Build per-name quantities, filtered to active sections / series.
        # Shelf unlocks: only for active sections.
        # Series unlocks: scaled to cover the active series count.
        quantities: dict[str, int] = {}
        for name, qty in ITEM_QUANTITIES.items():
            if name == ITEM_PROG_SERIES:
                if individual:
                    continue  # grouped item unused; per-series items added below
                # Need ceil(active_series_count / per_unlock) Progressive
                # Series Unlocks to cover all series in the active scope.
                n_groups = math.ceil(active_series_count / per_unlock)
                if self.distinct_bundles:
                    # The starting groups are already in hand, so they are not in the
                    # pool at all; with copies of one name they were extra copies.
                    for k in range(starting_unlock_count + 1, n_groups + 1):
                        quantities[series_bundle_name(k)] = 1
                else:
                    quantities[name] = n_groups
            elif name.startswith("Progressive Shelf Unlock ("):
                # Match on section id; drop if not in active set, or if this seed opens
                # bookcases some other way and these would be dead copies.
                section_id = name[len("Progressive Shelf Unlock ("):-1]
                if (section_id in active_ids and self.bookcase_unlocks
                        == self.options.bookcase_unlocks.option_progressive):
                    quantities[name] = qty
            elif name.startswith("Section Unlock ("):
                section_id = name[len("Section Unlock ("):-1]
                if (section_id in active_ids and self.bookcase_unlocks
                        == self.options.bookcase_unlocks.option_whole):
                    quantities[name] = qty
                # else: skip
            else:
                quantities[name] = qty
        if individual:
            # One item per ACTIVE series (self.series_order == all active series).
            for s in self.series_order:
                quantities[series_unlock_item_name(s)] = 1

        # Spare unlock copies, paid for out of filler (the pool is padded to the location
        # count, so raising these lowers filler by the same amount).
        #
        # A full or floor goal needs every series in its scope, which means a single unlock
        # sitting in a stalled game can end the run. Extra copies make the requirement "most
        # of them" instead of "all of them", and cost nothing once the player is at the cap:
        # the client already clamps to the last series and the last bookcase.
        #
        # Grouped only, and deliberately so. These two items are interchangeable, so a spare
        # is worth something; in individual/booksanity every item is one specific series or
        # book, so a duplicate unlocks nothing. Custom goals get their slack from the seed
        # trimming instead, so they are left alone here.
        if (not individual and not self.book_sanity
                and self.goal_value != self.options.goal.option_custom):
            # Series unlocks scale as a PERCENTAGE: there are ~80 of them, so a share of
            # the whole reads sensibly.
            # The buff/trap items join the pool further down, so they have to be counted
            # or the estimate reads ~46 slots richer than the seed really is.
            def _free_slots():
                return (target - sum(quantities.values())
                        - sum(self._optional_quantities().values()))

            spare_pct = self._ut_opt("spare_book_item_percent",
                                     self.options.spare_book_item_percent)
            pooled_groups = sorted(int(n[14:]) for n in quantities if n.startswith("Series Bundle "))
            if spare_pct > 0 and self.distinct_bundles and pooled_groups:
                # A spare is a second copy of a specific bundle: either copy opens it,
                # which is the same protection the fungible spares gave.
                extra = min(math.ceil(len(pooled_groups) * spare_pct / 100),
                            max(0, _free_slots()))
                for k in self.random.sample(pooled_groups, min(extra, len(pooled_groups))):
                    quantities[series_bundle_name(k)] += 1
            elif spare_pct > 0 and quantities.get(ITEM_PROG_SERIES, 0) > 0:
                base = quantities[ITEM_PROG_SERIES]
                # Clamped like the shelf side. At the capped 20% this has never bound in
                # testing, but overshooting does not fail loudly -- the guard quietly lifts
                # Series Unlocks into the starting inventory -- so it should not be able to
                # happen at all if a later config change makes the pool tighter.
                quantities[ITEM_PROG_SERIES] = base + min(
                    math.ceil(base * spare_pct / 100), max(0, _free_slots()))

            # Shelf unlocks take a COUNT PER BOOKCASE instead. Sections hold as few as
            # three, so a percentage either rounds away to nothing or hands a small
            # section a disproportionate share; a flat per-bookcase count gives every
            # section the same protection regardless of size.
            spare_shelf = self._ut_opt("spare_shelf_items",
                                       self.options.spare_shelf_items)
            shelf_base = sum(q for n, q in quantities.items()
                             if n.startswith("Progressive Shelf Unlock ("))
            # Clamp to what the seed can actually hold. Each step costs one item per
            # bookcase -- 71 slots at the full goal -- and asking for more than the free
            # slots does not fail loudly: the overshoot guard quietly lifts Series Unlocks
            # into the starting inventory, handing out free series nobody asked for. How
            # much room there is depends on the goal and on series_per_unlock, so a fixed
            # maximum would be wrong for one config or the other; this reduces the step
            # count until it fits, and says so.
            headroom = _free_slots()
            asked = spare_shelf
            while spare_shelf > 0 and shelf_base * spare_shelf > headroom:
                spare_shelf -= 1
            if spare_shelf < asked:
                print(f"[Librarian] spare_shelf_items {asked} does not fit this seed "
                      f"({headroom} free item slots, {shelf_base} bookcases); "
                      f"using {spare_shelf}.")
            if spare_shelf > 0:
                for name in list(quantities):
                    if name.startswith("Progressive Shelf Unlock ("):
                        base = quantities[name]
                        if base > 0:
                            quantities[name] = base + base * spare_shelf

        # Subtract precollected.
        for name in precollect_names:
            quantities[name] = max(0, quantities.get(name, 0) - 1)

        # Subtract items the user requested via start_inventory_from_pool.
        # AP's framework removes these from the pool AFTER create_items
        # returns; without pre-adjusting quantities here, the Major Magic
        # cap below can drop ALL copies of a skill the user wanted from
        # the pool, leaving zero copies for AP to precollect — silently
        # losing the user's request. Fixes "adding magic skills to
        # starting inventory does not work."
        #
        # multiworld.start_inventory_from_pool may not have an entry for
        # this player when the YAML doesn't set the option; use .get() to
        # default to an empty dict and skip the subtract step.
        sifp_option = self.multiworld.start_inventory_from_pool.get(self.player)
        sifp = sifp_option.value if sifp_option else {}
        for name, count in sifp.items():
            if name in quantities:
                quantities[name] = max(0, quantities[name] - count)

        # Major Magic: keep one copy per reachable level (levels_kept). At the
        # full goal that is all 45, so every skill reaches its max and every
        # skill's Mastery is earnable; the goal requires mm >= levels_kept
        # (set_rules) so no copy is redundant progression weight. levels_kept
        # self-limits for floor/custom goals, and the excess-drop below trims
        # the pool down to it; filler fills the freed slots to keep per-player
        # |items| == |locations|.
        major_magic_names = self._enabled_magic_names()
        levels_kept = self._levels_kept(self.max_reachable_rows)
        max_major_magic_needed = levels_kept
        total_major_magic = sum(quantities.get(n, 0) for n in major_magic_names)
        excess_magic = total_major_magic - max_major_magic_needed
        if excess_magic > 0:
            # Drop excess copies, taking from skills with the most
            # remaining quantity first (keeps each skill's available
            # count roughly proportional to its cap).
            removed = 0
            while removed < excess_magic:
                drop_skill = max(major_magic_names, key=lambda n: quantities.get(n, 0))
                if quantities.get(drop_skill, 0) <= 0:
                    break  # nothing left to remove (shouldn't happen)
                quantities[drop_skill] -= 1
                removed += 1

        # Buffs + traps go in every mode's pool, replacing filler (fewer boring items scatter to
        # other players); per-skill Mastery gating lives in the helper. In individual/book mode
        # these useful/trap items back-fill the count-gated locations (kept off the progression
        # fill by the item-rule ban). BookSanity injects its own copy in _create_items_book.
        for _bt_name, _bt_qty in self._optional_quantities().items():
            quantities[_bt_name] = _bt_qty

        # Pool-overshoot guard. Triggers on combinations like
        # series_per_unlock=2 + starting_count near max + custom goal with
        # low row_count (drops level-up + milestone locations from target
        # while pool stays full).
        #
        # Relief valve: lift extra Series Unlocks into starting inventory.
        # That strictly improves the player's starting state while
        # shrinking the in-pool item count 1-for-1. Skills are always
        # preserved — players expect a full set.
        total = sum(quantities.values())
        if total > target:
            excess = total - target
            # Only bundles with a copy still in the pool: the starting bundles keep a
            # zero entry here, and lifting one of those would relieve nothing.
            pooled = sorted(int(n[14:]) for n, q in quantities.items()
                            if q > 0 and n.startswith("Series Bundle "))
            series_qty = len(pooled) if self.distinct_bundles else quantities.get(ITEM_PROG_SERIES, 0)
            lift = min(series_qty, excess)
            if lift > 0:
                if self.distinct_bundles:
                    # The lowest numbers first: they are the groups nearest the start.
                    for k in pooled[:lift]:
                        nm = series_bundle_name(k)
                        quantities[nm] -= 1
                        if quantities[nm] <= 0:
                            del quantities[nm]
                        self.multiworld.push_precollected(self.create_item(nm))
                else:
                    quantities[ITEM_PROG_SERIES] = series_qty - lift
                    for _ in range(lift):
                        self.multiworld.push_precollected(
                            self.create_item(ITEM_PROG_SERIES))
                excess -= lift
                extra_series = lift * self.options.series_per_unlock.value
                print(f"[Librarian] pool-overshoot guard lifted {lift} "
                      f"Series Unlock(s) to starting inventory "
                      f"(~{extra_series} extra series unlocked at start) "
                      f"so all skills can stay in the pool.")
            if excess > 0:
                # Still over (or nothing to lift -- individual mode has no Progressive Series
                # Unlock). Magic + Mastery + Fatigue + bag items are all useful/trap now (optional),
                # so drop the surplus from them to fit the smaller goal.
                #
                # Order is deliberate, worst-to-keep first. It used to run magic first "(most
                # numerous)", which meant a trimmed goal stripped Progressive Insight and friends
                # while keeping every Fatigue trap -- a smaller seed made of debuffs. Traps go
                # first now, then the extras that only extend an already-maxed skill, then the bag,
                # and base magic last since that is what makes a skill work at all.
                for name in (_trap_names()
                             + _mastery_names()
                             + ["+2 Book Capacity", "+3 Book Capacity"]
                             + list(major_magic_names)):
                    if excess <= 0:
                        break
                    take = min(quantities.get(name, 0), excess)
                    if take:
                        quantities[name] -= take
                        excess -= take
            if excess > 0:
                raise OptionError(
                    f"Librarian: the item pool overshoots this goal's {target} checks "
                    f"by {excess} even after lifting Series Unlocks into the start and "
                    f"dropping optional items. Raise the custom goal.")

        self._drop_disabled_skills(quantities)   # magic the player turned off
        pool_items: list[LibrarianItem] = []
        for name, qty in quantities.items():
            for _ in range(qty):
                pool_items.append(self.create_item(name))

        # Pad with filler to fill remaining real-location slots.
        # (Pool size is now guaranteed <= target by the overshoot guard above.)
        filler_needed = target - len(pool_items)
        if filler_needed > 0:
            for i in range(filler_needed):
                f = _filler_items[i % len(_filler_items)]
                pool_items.append(self.create_item(f.name))

        self.multiworld.itempool.extend(pool_items)

    # Deep (count-gated) location categories: each is reachable only once many
    # distinct series are held. Leaving them as progression targets in the shared
    # cross-player fill makes it swap-storm, so individual mode forbids advancement
    # items on them via _ban_advancement_on_deep (set_rules); AP then back-fills
    # them with filler + useful items and progression routes only into shallow rows.
    _DEEP_CATEGORIES = frozenset((
        LibrarianLocationCategory.LEVEL_UP,
        LibrarianLocationCategory.ROW_COMPLETION,
        LibrarianLocationCategory.SECTION,
        LibrarianLocationCategory.FLOOR,
    ))

    def fill_hook(self, progitempool, usefulitempool, filleritempool, fill_locations) -> None:
        """Numbered book bundles with row checks: an order AP's fill can finish.

        Every bundle is its own item and a row needs the one or two bundles holding its
        volumes, so the reverse fill can strand itself: bundle k on a row that needs j,
        j on a row that needs k, both dead. Pulling the highest bundle first and offering
        the deepest rows first keeps every placement pointing downward, so no cycle forms;
        the chests, the only checks needing no bundle, stay free for the last one. Only
        this world's entries move, in the slots they already hold."""
        if not (self.random_bundle and self.numbered_book_bundles and self.check_by_series):
            return
        p = self.player
        prefix = "Book Bundle "
        slots = [i for i, it in enumerate(progitempool)
                 if it.player == p and it.name.startswith(prefix)]
        ours = sorted((progitempool[i] for i in slots), key=lambda it: int(it.name[len(prefix):]))
        for i, it in zip(slots, ours):
            progitempool[i] = it          # ascending: the fill pops the highest first

        def depth(loc) -> int:
            rname = loc.parent_region.name
            if rname.startswith(prefix):
                return int(rname[len(prefix):])
            return -1 if loc.name.startswith("Chest") else 0

        lslots = [i for i, loc in enumerate(fill_locations) if loc.player == p]
        ordered = sorted((fill_locations[i] for i in lslots), key=depth, reverse=True)
        for i, loc in zip(lslots, ordered):
            fill_locations[i] = loc

    def post_fill(self) -> None:
        """local_filler (default on): once the fill is done, bring our filler home."""
        if not self.options.local_filler or self.multiworld.players <= 1:
            return
        self._bring_filler_home()

    def _bring_filler_home(self) -> None:
        """Swap our filler that landed in other worlds with other players' non-progression
        items sitting on our checks.

        Locking filler onto our checks before the fill (what this replaced) left the
        progression fill too few open slots: it swapped tens of thousands of times in a
        4-player count seed and put every real item in the first quarter of the checks.
        Nothing is locked now, so the fill keeps every slot. Only non-progression items
        move here, so logic is unchanged, and a swap is made only where both locations
        accept the item they would get. Filler stays abroad only where we hold more of
        other players' progression than they hold of ours."""
        mw, p = self.multiworld, self.player
        real = set(mw.player_ids)
        state = CollectionState(mw)

        def free(loc) -> bool:
            it = loc.item
            return (loc.address is not None and it is not None and not loc.locked
                    and not it.advancement and it.player in real and it.code is not None)

        away = [loc for loc in mw.get_filled_locations()
                if loc.player != p and loc.player in real and free(loc) and loc.item.player == p
                and loc.item.classification == ItemClassification.filler]
        hosts: dict[int, list] = {}
        for loc in mw.get_locations(p):
            if free(loc) and loc.item.player != p:
                hosts.setdefault(loc.item.player, []).append(loc)
        if not away or not hosts:
            return
        away.sort(key=lambda l: (l.player, l.name))
        for lst in hosts.values():
            lst.sort(key=lambda l: l.name)
            self.random.shuffle(lst)
        for far in away:
            ours = far.item
            # first choice: an item that belongs to the world our filler sits in
            order = [far.player] + sorted(k for k in hosts if k != far.player)
            done = False
            for owner in order:
                lst = hosts.get(owner) or []
                for i in range(len(lst) - 1, max(len(lst) - 9, -1), -1):
                    home = lst[i]
                    theirs = home.item
                    if (far.can_fill(state, theirs, False) and home.can_fill(state, ours, False)):
                        far.item, home.item = theirs, ours
                        theirs.location, ours.location = far, home
                        lst.pop(i)
                        done = True
                        break
                if done:
                    break

    def _ban_advancement_on_deep(self, deep_categories) -> None:
        """Forbid advancement items on this player's deep count-gated locations so
        AP's progression fill skips them natively: Location.can_fill checks
        item_rule before (and short-circuits) the access rule, so a series/book
        item is rejected here without ever evaluating feasible_rows and no
        swap-storm forms. The locations stay DEFAULT, so AP's remaining_fill still
        fills them with filler + useful items (magic can land on level-ups). This
        replaces the old hand-rolled deep-lock."""
        p = self.player
        ban = lambda item: not item.advancement
        for loc in self.multiworld.get_unfilled_locations(p):
            data = location_dictionary.get(loc.name)
            if data is not None and data.category in deep_categories:
                add_item_rule(loc, ban)

    # Deep count-gated categories banned from advancement in book_sanity (see
    # _ban_advancement_on_deep).
    _DEEP_CATEGORIES_BOOK = frozenset((
        LibrarianLocationCategory.LEVEL_UP,
        LibrarianLocationCategory.BOOK_COMPLETION,
        LibrarianLocationCategory.SECTION,
        LibrarianLocationCategory.FLOOR,
    ))

    def _settle_bundle_size(self, target: int) -> int:
        """The bundle size this seed uses, clamped up until the pool fits the checks.

        Called from region creation (the bundle regions need it) and again from item
        creation; the first answer is kept, so both see the same size. A tracker re-gen
        reads the size the seed used from slot_data."""
        settled = getattr(self, "books_per_bundle_effective", None)
        if settled:
            return settled
        n_books = len(self.book_order)
        per = max(1, self._ut_opt("books_per_bundle", self.options.books_per_bundle))
        pt = self._ut_passthrough()
        if pt and "books_per_bundle" in pt:
            self.books_per_bundle_effective = per
            return per
        asked = per
        # The bookcase unlocks share this pool, so they come out of the head room too --
        # without them the clamp lets books_per_bundle sit low enough that bundles plus
        # bookcases outnumber the checks.
        shelf_pool = sum(
            q for nm, q in ITEM_QUANTITIES.items()
            if (nm.startswith("Progressive Shelf Unlock (")
                and self.bookcase_unlocks == self.options.bookcase_unlocks.option_progressive
                or nm.startswith("Section Unlock (")
                and self.bookcase_unlocks == self.options.bookcase_unlocks.option_whole)
            and nm[nm.index("(") + 1:-1] in self.active_section_ids)
        head_room = (target - sum(self._optional_quantities().values())
                     - len(_MAJOR_MAGIC_NAMES) * 10 - shelf_pool)
        # Two ceilings. The pool has to fit the checks, and -- when the bookcases are gated
        # too -- the bundle chain has to stay short enough to interleave with them. Books
        # are drawn library-wide, so a book needs its bundle AND its bookcase; at small
        # bundle sizes that conjunction leaves the fill with nowhere reachable to place the
        # next item. Measured: with bookcases open every size fills, with them gated the
        # small sizes fail, seed-dependently rather than at a clean threshold.
        # Rows as the checks need a shorter chain still: a row opens on its closing
        # volume, so the bundle chain and the bookcase chain interleave at every row.
        # Measured on the full goal with progressive bookcases: 154 bundles fail 4 of
        # 10, 110 or fewer fill 10 of 10. With the bookcases open, rows still interleave
        # the bundle chain with itself: 384 bundles failed 4 of 20 and 256 or fewer 0 of
        # 20, so row checks keep a looser cap there.
        chain_div = 5 if (self.check_by_series
                          or (self.check_by_count and self.numbered_book_bundles)) else 3
        if self.bookcase_unlocks != self.options.bookcase_unlocks.option_unlocked:
            chain_cap = max(1, target // chain_div)
        elif self.check_by_series:
            chain_cap = max(1, target // 2)
        else:
            chain_cap = n_books
        while per < n_books and (math.ceil(n_books / per) > max(1, head_room)
                                 or math.ceil(n_books / per) > chain_cap):
            per += 1
        if per != asked:
            print(f"[Librarian] books_per_bundle {asked} needs "
                  f"{math.ceil(n_books / asked)} bundles, more than this seed can place "
                  f"alongside its bookcase unlocks; using {per}.")
        self.books_per_bundle_effective = per
        return per

    def _create_items_bundle(self) -> None:
        """random_book_bundle pool: fungible Progressive Book Bundle items, one per
        books_per_bundle books in scope, plus the usual optional block and filler.

        Deliberately the same shape as the grouped series chain -- one repeated item, a
        count gate on the locations -- because that is the shape AP's fill handles best and
        the one this world already proves at 400 locations. The only difference is that it
        gates ~3000 book checks instead of 400 row checks.
        """
        mw = self.multiworld
        target = sum(len(r.locations) for r in mw.regions
                     if r.player == self.player) - 1

        n_books = len(self.book_order)
        per = self._settle_bundle_size(target)
        self._finish_bundle_pool(per, math.ceil(n_books / per), target)

    def _finish_bundle_pool(self, per: int, needed: int, target: int) -> None:
        """Build the bundle pool once the size is settled, whether this seed clamped it or
        a tracker re-gen read it back from slot_data."""
        mw = self.multiworld
        n_books = len(self.book_order)
        quantities: dict[str, int] = {ITEM_PROG_BUNDLE: needed}
        # Bookcases unlock progressively here too. Without these the mode generated fine and
        # was unplayable: no shelf unlock ever arrived, so no bookcase ever opened.
        active_ids = self.active_section_ids
        bmode = self.bookcase_unlocks
        bopt = self.options.bookcase_unlocks
        for _name, _qty in ITEM_QUANTITIES.items():
            is_shelf = _name.startswith("Progressive Shelf Unlock (")
            is_section = _name.startswith("Section Unlock (")
            if not (is_shelf or is_section):
                continue
            _sid = _name[_name.index("(") + 1:-1]
            if _sid not in active_ids:
                continue
            if is_shelf and bmode == bopt.option_progressive:
                quantities[_name] = _qty
            elif is_section and bmode == bopt.option_whole:
                quantities[_name] = _qty
            elif is_shelf and bmode == bopt.option_unlocked:
                for _ in range(_qty):
                    mw.push_precollected(self.create_item(_name))
        for bt_name, bt_qty in self._optional_quantities().items():
            quantities[bt_name] = bt_qty
        magic_keep = self._levels_kept(self.max_reachable_rows)
        for nm in self._enabled_magic_names():
            quantities[nm] = min(ITEM_QUANTITIES.get(nm, 0), magic_keep)

        # Start the player off so sphere 0 is not empty: starting_series_count bundles.
        start_bundles = max(1, self._ut_opt("starting_series_count",
                                            self.options.starting_series_count) // per)
        start_bundles = min(start_bundles, needed)
        if self.numbered_book_bundles:
            # Numbered: the first bundles are in hand, the rest are each their own item.
            del quantities[ITEM_PROG_BUNDLE]
            for k in range(1, start_bundles + 1):
                mw.push_precollected(self.create_item(book_bundle_name(k)))
            for k in range(start_bundles + 1, needed + 1):
                quantities[book_bundle_name(k)] = 1
        else:
            for _ in range(start_bundles):
                mw.push_precollected(self.create_item(ITEM_PROG_BUNDLE))
            quantities[ITEM_PROG_BUNDLE] = needed - start_bundles
        # Open the starting sections COMPLETELY, not just their first bookcase. Bundles
        # draw library-wide, so the early ones hand out books from everywhere; with only
        # one bookcase open there is almost nowhere to put them and the fill runs out of
        # reachable spots on the larger goals.
        if bmode != bopt.option_unlocked:
            for sid in (self.starting_section, self.starting_section_b):
                if not sid:
                    continue
                nm = (section_unlock_name(sid) if bmode == bopt.option_whole
                      else shelf_unlock_name(sid))
                for _ in range(quantities.get(nm, 0)):
                    quantities[nm] -= 1
                    mw.push_precollected(self.create_item(nm))

        self._drop_disabled_skills(quantities)   # magic the player turned off
        # A small goal has fewer checks than the optional block and the magic need. Drop
        # the surplus from them, worst-to-keep first as in the other pool builders;
        # bundles and bookcase unlocks are never dropped.
        excess = sum(max(0, q) for q in quantities.values()) - target
        for name in (_trap_names() + _mastery_names()
                     + ["+2 Book Capacity", "+3 Book Capacity"]
                     + list(self._enabled_magic_names())):
            if excess <= 0:
                break
            take = min(quantities.get(name, 0), excess)
            if take > 0:
                quantities[name] -= take
                excess -= take
        pool_items: list[LibrarianItem] = []
        for name, qty in quantities.items():
            for _ in range(max(0, qty)):
                pool_items.append(self.create_item(name))

        filler_needed = target - len(pool_items)
        if filler_needed < 0:
            raise OptionError(
                f"Librarian: random_book_bundle pool overshoots this goal's checks by "
                f"{-filler_needed} even after dropping optional items. Raise "
                f"books_per_bundle or the custom goal.")
        for i in range(filler_needed):
            pool_items.append(self.create_item(_filler_items[i % len(_filler_items)].name))
        mw.itempool.extend(pool_items)

    def _create_items_book(self) -> None:
        """BookSanity item pool: every book is its own item. Every bookcase is
        precollected (all shelves open -> book locations are depth-1), plus the
        starting series' books. Pool = the other book items + Major Magic
        (capped) + filler padded to the location count."""
        mw = self.multiworld
        if self.goal_value == self.options.goal.option_full:
            print("[Librarian] BookSanity + full goal (~3072 book checks): "
                  "generation's spoiler-playthrough step is quadratic in item "
                  "count and will be slow. A floor goal (floor_1/floor_2) "
                  "generates several times faster with ~1500 checks.")

        target = sum(len(r.locations) for r in mw.regions
                     if r.player == self.player) - 1
        active_ids = self.active_section_ids

        # Precollect all shelf unlocks (every bookcase open) + starting books.
        precollect_names: list[str] = []
        for name, qty in ITEM_QUANTITIES.items():
            if name.startswith("Progressive Shelf Unlock ("):
                sid = name[len("Progressive Shelf Unlock ("):-1]
                if sid in active_ids:
                    precollect_names.extend([name] * qty)
        starting_book_names = self.starting_book_names
        precollect_names.extend(starting_book_names)
        for name in precollect_names:
            mw.push_precollected(self.create_item(name))

        # One item per active book, minus the precollected starters.
        starting_ct: dict[str, int] = {}
        for n in starting_book_names:
            starting_ct[n] = starting_ct.get(n, 0) + 1
        pool_items: list[LibrarianItem] = []
        for (_ai, chapter, _sid, series_name) in self.active_books:
            n = book_item_name(series_name, chapter)
            if starting_ct.get(n, 0) > 0:
                starting_ct[n] -= 1
                continue
            pool_items.append(self.create_item(n))

        # Major Magic: keep one per reachable level (levels_kept), like the row
        # path; the goal requires mm >= levels_kept so none is redundant.
        levels_kept = self._levels_kept(self.max_reachable_rows)
        max_major_magic = levels_kept
        kept_magic = self._enabled_magic_names()
        magic_q = {n: ITEM_QUANTITIES.get(n, 0) for n in kept_magic}
        excess = sum(magic_q.values()) - max_major_magic
        while excess > 0 and kept_magic:
            drop = max(kept_magic, key=lambda n: magic_q.get(n, 0))
            if magic_q.get(drop, 0) <= 0:
                break
            magic_q[drop] -= 1
            excess -= 1
        for name, qty in magic_q.items():
            for _ in range(qty):
                pool_items.append(self.create_item(name))

        # Buffs + traps, same as the other modes (replaces filler). Mastery gated on the capped
        # magic counts above.
        for bt_name, bt_qty in self._optional_quantities().items():
            for _ in range(bt_qty):
                pool_items.append(self.create_item(bt_name))

        filler_needed = target - len(pool_items)
        if filler_needed < 0:
            # Overshoot relief (mirrors the row path): drop surplus optional items -- all
            # non-book, non-progression, so dropping them never affects winnability. Book
            # items are never dropped.
            #
            # Worst-to-keep order, same as the row path: traps, then the extras that only
            # extend an already-maxed skill, then the bag, then base magic. This used to walk
            # the pool backwards against an unordered set, so what survived depended on list
            # position rather than on whether the player was losing a debuff or their Insight
            # levels -- and a trimmed goal could leave a seed made largely of Fatigue.
            drop_order = (_trap_names() + _mastery_names()
                          + ["+2 Book Capacity", "+3 Book Capacity"]
                          + list(_MAJOR_MAGIC_NAMES))
            rank = {n: i for i, n in enumerate(drop_order)}
            droppable = sorted(
                (i for i, it in enumerate(pool_items) if it.name in rank),
                key=lambda i: rank[pool_items[i].name])
            remove = set(droppable[:-filler_needed])
            pool_items = [it for i, it in enumerate(pool_items) if i not in remove]
            filler_needed = target - len(pool_items)
            if filler_needed < 0:
                raise OptionError(
                    f"Librarian: individual_book_unlocks pool overshoots this goal's "
                    f"checks by {-filler_needed} even after dropping optional items "
                    f"(target={target}, pool={len(pool_items)}). Raise the custom goal.")
        for i in range(filler_needed):
            f = _filler_items[i % len(_filler_items)]
            pool_items.append(self.create_item(f.name))

        mw.itempool.extend(pool_items)

    def create_item(self, name: str) -> LibrarianItem:
        if name == VICTORY_ITEM_NAME:
            return LibrarianItem(name, ItemClassification.progression, None, self.player)
        item_data = item_dictionary[name]
        return LibrarianItem(
            name,
            item_data.classification,
            self.item_name_to_id[name],
            self.player,
        )

    def get_filler_item_name(self) -> str:
        return _filler_items[0].name  # "Whisper of Lore"

    # feasible_rows cache invalidation (individual_series_items mode). Any
    # collect/remove of one of this player's progression items bumps an O(1)
    # per-state stamp that _set_rules_individual's feasible_rows caches on, so its
    # dependent rules share one O(held) compute per state. Airtight: any relevant
    # mutation changes the stamp, so a matching stamp means prog is unchanged.
    # Grouped seeds never read the stamp -- a harmless unused increment there.
    def collect(self, state, item, *args, **kwargs) -> bool:
        # World.collect inlined (collect_item is not overridden here): the fill and the
        # playthrough collect millions of items with the big pools.
        changed = item.classification._value_ & 1 == 1
        if changed:
            sd = state.__dict__
            name = item.name
            state.prog_items[self.player][name] += 1
            if self._is_book_sanity:
                # book_sanity: feasible_books is an O(1) counter; section_done is
                # uncached (and rarely called -- section/floor locs hold FILLER,
                # so advancement sweeps skip them), so the general stamp is
                # unused here -- skip its per-collect bump entirely.
                if name.startswith("Book: "):
                    bk = self._bookcount_key
                    sd[bk] = sd.get(bk, 0) + 1
            else:
                sk = self._stamp_key
                sd[sk] = sd.get(sk, 0) + 1
                if name.startswith(_SERIES_ITEM_PREFIX):
                    sc = self._seriescount_key
                    sd[sc] = sd.get(sc, 0) + 1
                    bk = self._bookcount_key
                    sd[bk] = sd.get(bk, 0) + self._series_item_volumes.get(name, 0)
                elif name.startswith("Series Bundle "):
                    self._held_add(sd, self._sgroups_key, int(name[14:]))
                elif name == ITEM_PROG_SERIES:
                    self._held_add(sd, self._sgroups_key, state.prog_items[self.player][name])
                elif name.startswith("Book Bundle "):
                    k = int(name[12:])
                    self._held_add(sd, self._bbundles_key, k)
                    self._bundle_delta(sd, k, +1)
                elif name == ITEM_PROG_BUNDLE:
                    # Fungible copies: the count is the state, the prefix count below
                    # reads it directly, so no per-collect bookkeeping is needed.
                    pass
        return changed

    def _bundle_tables(self):
        """Per bundle k: the gates of its books, and the series it touches; per series:
        how many volumes it has and its gate. Built once, from book_order and the settled
        bundle size, so collect/remove can keep running counts instead of re-walking."""
        tables = self.__dict__.get("_b2_tables")
        if tables is not None:
            return tables
        per = getattr(self, "books_per_bundle_effective", None) or max(
            1, self._ut_opt("books_per_bundle", self.options.books_per_bundle))
        pos = {name: i for i, name in enumerate(self.book_order)}
        bundle_gates: dict[int, list[tuple[tuple[str, int], int]]] = {}
        bundle_series: dict[int, list[int]] = {}
        series_info: list[tuple[int, tuple[str, int]]] = []   # (volumes held in order, gate)
        for sec in self.active_sections:
            for ser in sec.series:
                gate = self._shelf_gate(sec.id, ser.name)
                si = len(series_info)
                n = 0
                per_bundle: dict[int, int] = {}
                for ch in range(ser.volumes):
                    i = pos.get(book_item_name(ser.name, ch))
                    if i is None:
                        continue
                    n += 1
                    k = i // per + 1
                    per_bundle[k] = per_bundle.get(k, 0) + 1
                series_info.append((n, gate))
                for k, cnt in per_bundle.items():
                    bundle_gates.setdefault(k, []).append((gate, cnt))
                    bundle_series.setdefault(k, []).extend([si] * cnt)
        tables = (bundle_gates, bundle_series, series_info)
        self.__dict__["_b2_tables"] = tables
        return tables

    def _bundle_delta(self, sd: dict, k: int, sign: int) -> None:
        """Apply bundle k arriving (+1) or leaving (-1) to the running counts."""
        bundle_gates, bundle_series, series_info = self._bundle_tables()
        if k not in bundle_gates:
            return
        bg = dict(sd.get(self._bgate_key) or {})
        for gate, cnt in bundle_gates[k]:
            bg[gate] = bg.get(gate, 0) + sign * cnt
        sd[self._bgate_key] = bg
        bs = dict(sd.get(self._bser_key) or {})
        br = dict(sd.get(self._brow_key) or {})
        for si in bundle_series[k]:
            need, gate = series_info[si]
            before = bs.get(si, 0)
            after = before + sign
            bs[si] = after
            if sign > 0 and after == need:
                br[gate] = br.get(gate, 0) + 1
            elif sign < 0 and before == need:
                br[gate] = br.get(gate, 0) - 1
        sd[self._bser_key] = bs
        sd[self._brow_key] = br

    @staticmethod
    def _held_add(sd: dict, key: str, k: int) -> None:
        cur = sd.get(key)
        sd[key] = (cur | {k}) if cur else frozenset((k,))

    @staticmethod
    def _held_drop(sd: dict, key: str, k: int) -> None:
        cur = sd.get(key)
        if cur and k in cur:
            sd[key] = cur - {k}

    def remove(self, state, item, *args, **kwargs) -> bool:
        changed = super().remove(state, item, *args, **kwargs)
        if changed:
            sd = state.__dict__
            name = item.name
            if self._is_book_sanity:
                if name.startswith("Book: "):
                    bk = self._bookcount_key
                    sd[bk] = sd.get(bk, 0) - 1
            else:
                sk = self._stamp_key
                sd[sk] = sd.get(sk, 0) + 1
                if name.startswith(_SERIES_ITEM_PREFIX):
                    sc = self._seriescount_key
                    sd[sc] = sd.get(sc, 0) - 1
                    bk = self._bookcount_key
                    sd[bk] = sd.get(bk, 0) - self._series_item_volumes.get(name, 0)
                elif name.startswith("Series Bundle "):
                    self._held_drop(sd, self._sgroups_key, int(name[14:]))
                elif name == ITEM_PROG_SERIES:
                    # the copy that just left was the highest-numbered group held
                    self._held_drop(sd, self._sgroups_key,
                                    state.prog_items[self.player][name] + 1)
                elif name.startswith("Book Bundle "):
                    k = int(name[12:])
                    self._held_drop(sd, self._bbundles_key, k)
                    self._bundle_delta(sd, k, -1)
                elif name == ITEM_PROG_BUNDLE:
                    pass
        return changed

    # ------------------------------------------------------------------
    # set_rules (individual_series_items mode)
    # ------------------------------------------------------------------

    def _set_rules_individual(self) -> None:
        """Access rules when every series is its own item. Row/section/floor/
        goal rules check `has(series item, 1)` instead of a grouped
        Progressive-Series-Unlock count threshold. Kept separate from the
        grouped set_rules so the default path is byte-for-byte untouched.

        feasible_rows here can't use the grouped (series_count, shelf_sum) cache
        marker -- with independent per-series items it's no longer a complete key
        (different series sets can share a sum). It iterates only held items to
        stay O(held) rather than O(all series)."""
        mw = self.multiworld
        p = self.player
        active_sections = self.active_sections
        shelf_req = self.shelf_req

        shelf_names = {sec.id: shelf_unlock_name(sec.id) for sec in active_sections}

        # Per-state mutation stamp (bumped in collect/remove); used by section_done's
        # cache below.
        stamp_key = f"_librarian_stamp_{p}"

        # feasible_rows = number of distinct series items this player holds. Every
        # bookcase is precollected (create_items), so has(shelf, shelf_req) is always
        # true and a row is finishable iff its series item is held. Maintained as an
        # O(1) incremental counter in collect/remove (carried across copy() by
        # _librarian_carry_state), exactly like book_sanity's feasible_books.
        seriescount_key = self._seriescount_key

        def feasible_rows(state) -> int:
            return state.__dict__.get(seriescount_key, 0)

        # Books held, summed by collect/remove from each series' own volume count. Series
        # are 3, 5 or 10 volumes, so this cannot be feasible_rows scaled by an average.
        bookcount_key = self._bookcount_key

        def feasible_books(state) -> int:
            return state.__dict__.get(bookcount_key, 0)

        # Every bookcase is precollected in this mode, so a row costs exactly its series
        # item -- and a book costs the same, since nothing gates books individually here.
        def row_rule(_sec, ser):
            # "in" rather than ">= 1": a held item always has a count of one or more
            # (remove deletes the entry at zero), and a miss costs no __missing__ call.
            return lambda state, iname=series_unlock_item_name(ser.name): (
                iname in state.prog_items[p])

        def book_rule(sec, ser, _ch):
            return row_rule(sec, ser)

        self._apply_check_locations(row_rule, book_rule, feasible_books)

        # Precompute per-section requirements (shelf name, bookcase count, and the
        # series item names) so section_done does no string-formatting per call.
        section_reqs = {
            sec.id: (
                shelf_names[sec.id],
                sec.bookcase_count,
                [series_unlock_item_name(ser.name) for ser in sec.series],
            )
            for sec in active_sections
        }
        secdone_key = f"_librarian_secdone_indiv_{p}"

        def section_done(state, sec) -> bool:
            # Stamp-cached per section (goal/floor/section-completion rules all
            # call this; goal iterates every section). Same O(1) invalidation as
            # feasible_rows: a matching stamp means prog is unchanged.
            stamp = state.__dict__.get(stamp_key, 0)
            cache = state.__dict__.get(secdone_key)
            if cache is None or cache[0] != stamp:
                cache = (stamp, {})
                state.__dict__[secdone_key] = cache
            memo = cache[1]
            r = memo.get(sec.id)
            if r is not None:
                return r
            shelf_name, bc, series_items = section_reqs[sec.id]
            r = state.has(shelf_name, p, bc)
            if r:
                for iname in series_items:
                    if not state.has(iname, p, 1):
                        r = False
                        break
            memo[sec.id] = r
            return r

        # Section region access + per-row + section-completion rules.
        for section in active_sections:
            entrance = mw.get_entrance(f"Open Section {section.id}", p)
            entrance.access_rule = (
                lambda state, sname=shelf_names[section.id]:
                state.has(sname, p, 1)
            )

            sec_loc = mw.get_location(section_completion_name(section.id), p)
            sec_loc.access_rule = (
                lambda state, sec=section: section_done(state, sec)
            )

        # Floor completions.
        floor_sections: dict[int, list] = {}
        for sec in active_sections:
            floor_sections.setdefault(sec.floor, []).append(sec)
        for floor_n, sections_in_floor in floor_sections.items():
            floor_loc = mw.get_location(f"Floor {floor_n} Complete", p)

            def make_floor_rule(secs):
                def rule(state):
                    for s in secs:
                        if not section_done(state, s):
                            return False
                    return True
                return rule
            floor_loc.access_rule = make_floor_rule(sections_in_floor)

        # Level-up rules — only for level-up locations that were created.
        max_rows = self.max_reachable_rows
        for level_n in range(1, data.MAX_PLAYER_LEVEL + 1):
            if data.XP_CURVE[level_n - 1] > max_rows:
                continue  # location was not created
            rows_needed = data.XP_CURVE[level_n - 1]
            loc = mw.get_location(f"Reached Level {level_n}", p)
            loc.access_rule = (
                lambda state, n=rows_needed: feasible_rows(state) >= n
            )

        # Row-completion milestones (only created for the deep-chain opt-in).
        if self._keep_row_completions():
            for thresh in ROW_COMPLETION_THRESHOLDS:
                if thresh > max_rows:
                    continue  # location was not created
                loc = mw.get_location(f"Complete {thresh} Rows", p)
                loc.access_rule = (lambda state, n=thresh: feasible_rows(state) >= n)

        # Goal — full / floor only (custom is rejected in create_items): every
        # active section fully cleared. Equivalent to feasible_rows == total rows:
        # every row finishable means every series is held AND its shelf_req is met,
        # and since each section's max shelf_req equals its bookcase_count, every
        # bookcase is open too -> every section done. Reuses the cached
        # feasible_rows instead of iterating every section x section_done.
        # custom: the same counter against the player's own row target, capped at what this
        # goal's sections actually hold so an over-large target cannot be unwinnable.
        # The goal counts whatever this seed checks: rows under check_mode series, books
        # otherwise. Both counters are exact, so neither needs a conversion.
        custom = self.goal_value == self.options.goal.option_custom
        if self.check_by_series:
            total_active_rows = sum(len(sec.series) for sec in active_sections)
            need = (min(self._custom_goal_count(False), total_active_rows)
                    if custom else total_active_rows)
            counter = feasible_rows
        else:
            total_active_books = sum(sec.volume_count for sec in active_sections)
            need = (min(self._custom_goal_count(True), total_active_books)
                    if custom else total_active_books)
            counter = feasible_books
        goal = mw.get_location(GOAL_LOCATION_NAME, p)
        goal.access_rule = (lambda state, n=need, f=counter: f(state) >= n)

        self._ban_advancement_on_deep(self._DEEP_CATEGORIES)

        mw.completion_condition[p] = lambda state: state.has(VICTORY_ITEM_NAME, p)

    # ------------------------------------------------------------------
    # set_rules — access rules per region/location
    # ------------------------------------------------------------------

    def _apply_check_locations(self, row_rule, book_rule, feasible_books) -> None:
        """Attach an unlock mode's requirements to whichever locations the check mode built.

        The unlock mode decides what it costs to reach a row or a book; the check mode
        decides which of those the seed actually checks. Splitting the two is the whole
        point of the 3.0.0 option matrix -- before this, each unlock mode hard-coded the
        row locations it expected and broke the moment another check mode ran.

        row_rule(sec, ser)        -> rule for completing that row
        book_rule(sec, ser, ch)   -> rule for shelving that book, or None to skip it
        feasible_books(state)     -> how many books the state can already shelve; it also
                                     gates the "Correctly shelve N books" milestones
        """
        mw, p = self.multiworld, self.player
        if self.book_checks:
            for thresh in BOOK_COMPLETION_THRESHOLDS:
                if thresh <= self.max_reachable_books:
                    mw.get_location(f"Correctly shelve {thresh} books", p).access_rule = (
                        lambda state, n=thresh: feasible_books(state) >= n)
        if self.check_by_count:
            for n in self.count_ticks:
                mw.get_location(f"Shelved {n} Books", p).access_rule = (
                    lambda state, k=n: feasible_books(state) >= k)
            return
        if self.check_by_series:
            for sec in self.active_sections:
                for ser in sec.series:
                    mw.get_location(f"Shelf: {sec.id} - {data.display_name(ser.name)}", p).access_rule = (
                        row_rule(sec, ser))
            return
        for sec in self.active_sections:
            for ser in sec.series:
                for ch in range(ser.volumes):
                    rule = book_rule(sec, ser, ch)
                    if rule is None:
                        continue
                    mw.get_location(_book_name(sec.id, ser.name, ch), p).access_rule = rule

    def _set_rules_bundle(self) -> None:
        """random_book_bundle rules: each book check is gated on how many bundles the
        player holds, by that book's position in book_order.

        A count gate on one fungible item, which is the same shape as the grouped series
        chain -- not the per-item lookup booksanity uses. state.count is O(1) for a single
        name, so none of booksanity's caching machinery is needed here.
        """
        mw = self.multiworld
        p = self.player
        active_sections = self.active_sections

        per = getattr(self, "books_per_bundle_effective", None) or max(
            1, self._ut_opt("books_per_bundle", self.options.books_per_bundle))
        # book_order position -> bundles required to have reached it.
        need_at = {name: (idx // per) + 1 for idx, name in enumerate(self.book_order)}

        # How many bundles it takes to hold a whole series: the position of its LAST book.
        def series_need(ser) -> int:
            return max((need_at.get(book_item_name(ser.name, ch), 1)
                        for ch in range(ser.volumes)), default=1)

        total_books = sum(s.volume_count for s in active_sections)

        # Everything count-gated -- count rungs, milestones, levels, the goal -- reads how
        # many books the player can shelve, and that is NOT bundles x per: a held book only
        # counts once its bookcase is open. Reading the bundle count alone put "shelve 400
        # books" in logic for a player holding 57 bundles with six bookcases open and 180
        # books shelvable. Grouped by gate (one per section, or per row tier under
        # progressive bookcases) with the bundle positions of its books and rows sorted,
        # so a count is one bisect per gate rather than a walk of the library, and cached
        # on the state the way the progressive rules cache theirs.
        # Per bundle: the bookcase gate of each book in it. Per series: the bundles that
        # hold its volumes and its gate. A held SET rather than a count, since numbered
        # bundles arrive in any order (a fungible copy counts as the next number).
        bundle_books: dict[int, list[tuple[str, int]]] = {}
        series_needs: list[tuple[frozenset, str, int]] = []
        for sec in active_sections:
            for ser in sec.series:
                gname, gn = self._shelf_gate(sec.id, ser.name)
                ks = set()
                for ch in range(ser.volumes):
                    k = need_at.get(book_item_name(ser.name, ch))
                    if k is None:
                        continue
                    ks.add(k)
                    bundle_books.setdefault(k, []).append((gname, gn))
                if ks:
                    series_needs.append((frozenset(ks), gname, gn))
        bbundles_key = self._bbundles_key
        bgate_key, brow_key = self._bgate_key, self._brow_key
        stamp_key = self._stamp_key
        empty: frozenset = frozenset()
        cache_attr = f"_librarian_bundle_feasible_{p}"
        numbered = self.numbered_book_bundles
        if numbered:
            self._bundle_tables()   # built now, before any state collects a bundle
        else:
            # Fungible: the k-th copy opens the k-th slice, so what is shelvable is a
            # prefix of book_order, and a count per gate is a bisect over sorted
            # positions. No per-collect bookkeeping, which is what keeps this shape
            # cheap at 1536 bundles.
            gates: dict[tuple[str, int], tuple[list[int], list[int]]] = {}
            for sec in active_sections:
                for ser in sec.series:
                    gb, gr = gates.setdefault(self._shelf_gate(sec.id, ser.name), ([], []))
                    ks = [need_at[book_item_name(ser.name, ch)] for ch in range(ser.volumes)
                          if book_item_name(ser.name, ch) in need_at]
                    gb.extend(ks)
                    if ks:
                        gr.append(max(ks))
            gate_list = [(g, n, sorted(b), sorted(r)) for (g, n), (b, r) in gates.items()]

        def _feasible(state) -> tuple[int, int]:
            # Keyed on the change stamp: every collect or remove of this player's items
            # bumps it, and comparing the held set itself is O(n) per rung.
            sd = state.__dict__
            marker = sd.get(stamp_key, 0)
            cached = sd.get(cache_attr)
            if cached is not None and cached[0] == marker:
                return cached[1]
            prog = state.prog_items[p]
            books = rows = 0
            if numbered:
                for (gname, gn), cnt in (sd.get(bgate_key) or {}).items():
                    if gn == 0 or prog[gname] >= gn:
                        books += cnt
                for (gname, gn), cnt in (sd.get(brow_key) or {}).items():
                    if gn == 0 or prog[gname] >= gn:
                        rows += cnt
            else:
                held = prog[ITEM_PROG_BUNDLE]
                for gname, gn, bpos, rpos in gate_list:
                    if gn and prog[gname] < gn:
                        continue
                    books += bisect.bisect_right(bpos, held)
                    rows += bisect.bisect_right(rpos, held)
            sd[cache_attr] = (marker, (books, rows))
            return books, rows

        def feasible_books(state) -> int:
            return _feasible(state)[0]

        def feasible_rows(state) -> int:
            return _feasible(state)[1]

        # A book needs its bundle AND its bookcase. The bundle half stays a depth-1 count:
        # the chain is ordered, so "all of a series" is just its last book's position.
        for sec in active_sections:
            gname, _ = self._shelf_gate(sec.id, sec.series[0].name)
            mw.get_entrance(f"Open Section {sec.id}", p).access_rule = (
                lambda state, sname=gname: state.has(sname, p, 1))

        def row_rule(sec, ser):
            sname, sn = self._shelf_gate(sec.id, ser.name)
            reqs = tuple(self._book_bundle_req(k) for k in sorted(
                {need_at.get(book_item_name(ser.name, ch), 1) for ch in range(ser.volumes)}))
            if not self.numbered_book_bundles:
                reqs = reqs[-1:]      # one fungible item: the highest count covers the rest

            # state.has spelled out on the item table: these rules run millions of times.
            def rule(state, reqs=reqs, sname=sname, sn=sn) -> bool:
                prog = state.prog_items[p]
                if prog.get(sname, 0) < sn:
                    return False
                for gi, gc in reqs:
                    if prog.get(gi, 0) < gc:
                        return False
                return True
            rule.needs = ((sname, sn),) + reqs
            return rule

        def book_rule(sec, ser, ch):
            n = need_at.get(book_item_name(ser.name, ch))
            if n is None:
                return None
            sname, sn = self._shelf_gate(sec.id, ser.name)
            gi, gc = self._book_bundle_req(n)
            rule = lambda state, gi=gi, gc=gc, sname=sname, sn=sn: (
                (prog := state.prog_items[p]).get(gi, 0) >= gc and prog.get(sname, 0) >= sn)
            rule.needs = ((gi, gc), (sname, sn))
            return rule

        self._apply_check_locations(row_rule, book_rule, feasible_books)

        for k in sorted(bundle_books):
            try:
                ent = mw.get_entrance(f"Open Book Bundle {k}", p)
            except KeyError:
                continue          # count mode keeps its rungs in the library
            gi, gc = self._book_bundle_req(k)
            ent.access_rule = (
                lambda state, gi=gi, gc=gc: state.prog_items[p].get(gi, 0) >= gc)
            ent.access_rule.need = (gi, gc)

        # A section or floor is complete with every bundle holding its books in hand and
        # every one of its bookcases open.
        section_bundles = {
            sec.id: frozenset(need_at.get(book_item_name(ser.name, ch), 1)
                              for ser in sec.series for ch in range(ser.volumes))
            for sec in active_sections}
        def bundles_held(state, ks: frozenset) -> bool:
            if numbered:
                return ks <= (state.__dict__.get(bbundles_key) or empty)
            return state.prog_items[p][ITEM_PROG_BUNDLE] >= max(ks) if ks else True

        for sec in active_sections:
            gitem, gn = self._section_gate(sec)
            mw.get_location(section_completion_name(sec.id), p).access_rule = (
                lambda state, ks=section_bundles[sec.id], gi=gitem, gn=gn: (
                    bundles_held(state, ks) and state.has(gi, p, gn)))

        floors: dict[int, list] = {}
        for sec in active_sections:
            floors.setdefault(sec.floor, []).append(sec)
        for fl, secs in floors.items():
            fks = frozenset().union(*(section_bundles[sec.id] for sec in secs))
            fgates = [self._section_gate(sec) for sec in secs]
            mw.get_location(f"Floor {fl} Complete", p).access_rule = (
                lambda state, ks=fks, gs=fgates: (
                    bundles_held(state, ks)
                    and all(state.has(gi, p, gn) for gi, gn in gs)))

        total_rows = sum(len(sec.series) for sec in active_sections)

        # The player levels up per ROW shelved, so the XP curve is compared against rows.
        # This used to scale it by an average books-per-row, which is the same rows-for-books
        # substitution that put the row-completion tracker out in 2.0.3.
        max_rows = self.max_reachable_rows
        for level_n in range(1, data.MAX_PLAYER_LEVEL + 1):
            if data.XP_CURVE[level_n - 1] > max_rows:
                continue
            mw.get_location(f"Reached Level {level_n}", p).access_rule = (
                lambda state, n=data.XP_CURVE[level_n - 1]: feasible_rows(state) >= n)

        if self.check_by_count:
            books_needed = (min(self._custom_goal_count(True), total_books)
                            if self.goal_value == self.options.goal.option_custom
                            else total_books)
            mw.get_location(GOAL_LOCATION_NAME, p).access_rule = (
                lambda state, n=books_needed: feasible_books(state) >= n)
        elif self.check_by_series:
            # Rows are the checks here, so the milestones and the goal are row-shaped too.
            if self._keep_row_completions():
                for idx, thresh in enumerate(ROW_COMPLETION_THRESHOLDS):
                    if thresh > total_rows:
                        continue
                    mw.get_location(f"Complete {thresh} Rows", p).access_rule = (
                        lambda state, n=thresh: feasible_rows(state) >= n)
            rows_needed = (min(self._custom_goal_count(False), total_rows)
                           if self.goal_value == self.options.goal.option_custom
                           else total_rows)
            mw.get_location(GOAL_LOCATION_NAME, p).access_rule = (
                lambda state, n=rows_needed: feasible_rows(state) >= n)
        else:
            # The book-completion milestones were set in _apply_check_locations.
            books_needed = (min(self._custom_goal_count(True), total_books)
                            if self.goal_value == self.options.goal.option_custom
                            else total_books)
            mw.get_location(GOAL_LOCATION_NAME, p).access_rule = (
                lambda state, n=books_needed: feasible_books(state) >= n)
        self._ban_advancement_on_deep(self._DEEP_CATEGORIES_BOOK)
        mw.completion_condition[p] = lambda state: state.has(VICTORY_ITEM_NAME, p)

    def _set_rules_book(self) -> None:
        """Access rules for BookSanity. Each book location needs only its own
        book item (all shelves precollected -> depth-1). Count-gated locations
        (level-ups, 'Correctly shelve N books', section/floor completions, goal) gate on
        feasible_books = number of distinct held book items (all placeable)."""
        mw = self.multiworld
        p = self.player
        active_sections = self.active_sections

        # Per-section book-item lists (section completion needs them all) + the
        # global set of active book-item names (feasible_books membership test).
        section_book_items: dict[str, list[str]] = {}
        all_book_item_names: set[str] = set()
        for sec in active_sections:
            names = [book_item_name(ser.name, ch)
                     for ser in sec.series for ch in range(ser.volumes)]
            section_book_items[sec.id] = names
            all_book_item_names.update(names)

        stamp_key = f"_librarian_stamp_{p}"
        fb_cache_key = f"_librarian_feasible_books_{p}"
        secdone_key = f"_librarian_secdone_book_{p}"

        # feasible_books = the incremental book counter maintained in
        # collect/remove (carried across copy() by _librarian_carry_state). O(1)
        # per call instead of O(held) -- the top fill hotspot.
        bookcount_key = self._bookcount_key

        def feasible_books(state) -> int:
            return state.__dict__.get(bookcount_key, 0)

        # Uncached: book_sanity skips the per-collect general-stamp bump (see
        # collect), and section/floor locations hold FILLER so advancement
        # sweeps skip them -- section_done is only hit by get_all_state / the
        # verify sweep, so an O(section-books) recompute is cheap overall.
        def section_done_book(state, sid) -> bool:
            prog = state.prog_items[p]
            for iname in section_book_items[sid]:
                if prog.get(iname, 0) < 1:
                    return False
            return True

        # Rows the player could actually FINISH: series whose every volume is held.
        #
        # Levels are earned by finishing rows, and XP_CURVE counts rows, so the level rules
        # cannot use feasible_books. Comparing a row threshold against a book count asked for
        # "254 books" where it meant 254 rows, and with 3072 books in play that put all 45
        # levels in sphere 1 -- a tracker would call the whole ladder reachable immediately.
        # Holding N books is not N rows: a row needs its whole set.
        #
        # Uncached for the same reason section_done_book is: level-ups are in
        # _DEEP_CATEGORIES_BOOK, so they hold filler and advancement sweeps skip them.
        series_book_items: list[list[str]] = [
            [book_item_name(ser.name, ch) for ch in range(ser.volumes)]
            for sec in active_sections for ser in sec.series
        ]

        def feasible_rows_book(state) -> int:
            prog = state.prog_items[p]
            done = 0
            for names in series_book_items:
                for iname in names:
                    if prog.get(iname, 0) < 1:
                        break
                else:
                    done += 1
            return done

        # Per-book locations (depth-1) + section completions. The rule inlines
        # has() (state.prog_items[p][n] >= 1); this lambda is evaluated a huge
        # number of times per fill, so skipping the method call is a real win.
        # Under count mode the checks are the count rungs instead, and every held book
        # can be shelved (all bookcases open), so a rung needs that many book items.
        if self.check_by_count:
            for n in self.count_ticks:
                mw.get_location(f"Shelved {n} Books", p).access_rule = (
                    lambda state, k=n: state.__dict__.get(bookcount_key, 0) >= k)
        for sec in active_sections:
            if not self.check_by_count:
                for ser in sec.series:
                    for ch in range(ser.volumes):
                        iname = book_item_name(ser.name, ch)
                        loc = mw.get_location(_book_name(sec.id, ser.name, ch), p)
                        loc.access_rule = (
                            lambda state, n=iname: n in state.prog_items[p])
            sec_loc = mw.get_location(section_completion_name(sec.id), p)
            sec_loc.access_rule = (
                lambda state, sid=sec.id: section_done_book(state, sid))

        # Floor completions.
        floor_sections: dict[int, list[str]] = {}
        for sec in active_sections:
            floor_sections.setdefault(sec.floor, []).append(sec.id)
        for floor_n, sids in floor_sections.items():
            floor_loc = mw.get_location(f"Floor {floor_n} Complete", p)

            def make_floor(ids):
                def rule(state):
                    for sid in ids:
                        if not section_done_book(state, sid):
                            return False
                    return True
                return rule
            floor_loc.access_rule = make_floor(sids)

        # Level-ups (only those created) + book-completion milestones. The level filter
        # matches create_regions, which has always filtered on max_reachable_ROWS -- this
        # side filtered on books, so the two disagreed about which levels exist.
        #
        # Two units live here on purpose: levels count ROWS (XP_CURVE), the completion
        # milestones count BOOKS. Conflating them is exactly what broke this.
        max_rows = self.max_reachable_rows
        max_books = self.max_reachable_books
        for level_n in range(1, data.MAX_PLAYER_LEVEL + 1):
            if data.XP_CURVE[level_n - 1] > max_rows:
                continue
            loc = mw.get_location(f"Reached Level {level_n}", p)
            loc.access_rule = (
                lambda state, n=data.XP_CURVE[level_n - 1]:
                feasible_rows_book(state) >= n)

        if not self.check_by_count:      # count mode has rungs instead of milestones
            for thresh in BOOK_COMPLETION_THRESHOLDS:
                if thresh > max_books:
                    continue
                loc = mw.get_location(f"Correctly shelve {thresh} books", p)
                loc.access_rule = (lambda state, n=thresh: feasible_books(state) >= n)

        # custom counts BOOKS here, not rows: 400 rows hold 3072 books, so a row-shaped
        # target would end the run almost immediately. Capped at the goal's own book total.
        total_active_books = sum(s.volume_count for s in active_sections)
        if self.goal_value == self.options.goal.option_custom:
            books_needed = min(self._custom_goal_count(True), total_active_books)
        else:
            books_needed = total_active_books
        goal = mw.get_location(GOAL_LOCATION_NAME, p)
        goal.access_rule = (
            lambda state, n=books_needed: feasible_books(state) >= n)
        self._ban_advancement_on_deep(self._DEEP_CATEGORIES_BOOK)
        mw.completion_condition[p] = lambda state: state.has(VICTORY_ITEM_NAME, p)

    def set_rules(self) -> None:
        self._set_rules_by_mode()
        self._reach_open_regions_directly()

    def _reach_open_regions_directly(self) -> None:
        """Let every location in an always-open region answer can_reach with its access
        rule alone (see LibrarianLocation). Runs after all of this world's rules are set,
        so the entrances can be read: a region is always open when every step back to
        the origin is its only entrance and carries no rule.

        A location also skips the region test when its own rule already demands what
        the one entrance to its region demands (rules tag that as "needs", entrances as
        "need"): a book in a bundle's region asks for that bundle itself.

        The goal keeps the region test, behind its rule. The spoiler prints paths from
        the region cache of the state that has just reached the goal, and this is what
        fills it."""
        origin = self.origin_region_name
        always_open: dict = {}

        def is_open(region) -> bool:
            known = always_open.get(region)
            if known is None:
                if region.name == origin:
                    known = True
                else:
                    ents = region.entrances
                    known = (len(ents) == 1 and "access_rule" not in ents[0].__dict__
                             and ents[0].parent_region is not None
                             and is_open(ents[0].parent_region))
                always_open[region] = known
            return known

        def rule_opens(loc) -> bool:
            ents = loc.parent_region.entrances
            if len(ents) != 1 or ents[0].parent_region is None or not is_open(ents[0].parent_region):
                return False
            need = getattr(ents[0].access_rule, "need", None)
            needs = getattr(loc.access_rule, "needs", ())
            return need is not None and any(
                item == need[0] and count >= need[1] for item, count in needs)

        for loc in self.multiworld.get_locations(self.player):
            if loc.name == GOAL_LOCATION_NAME:
                loc.reach_rule_first()
            elif is_open(loc.parent_region) or rule_opens(loc):
                loc.reach_directly()

        # The same for entrances that leave an always-open region. Every bundle has its
        # own region, so a state's region update tries up to 1536 closed entrances each
        # time one of our items arrives. Entrance.can_reach is the parent test, the rule
        # and the path note; with the parent always open only the last two are left, and
        # a rule that is one item count (tagged "need" where it is set) is read in place.
        p = self.player
        for region in self.multiworld.get_regions(p):
            if not is_open(region):
                continue
            for ent in region.exits:
                if ent.hide_path or "can_reach" in ent.__dict__:
                    continue
                rule = ent.access_rule
                need = getattr(rule, "need", None)
                step = (ent.name, region)
                if need is not None:
                    def can_reach(state, ent=ent, step=step, item=need[0], count=need[1]) -> bool:
                        if state.prog_items[p].get(item, 0) >= count:
                            path = state.path
                            if ent not in path:
                                path[ent] = (step[0], path.get(step[1], (step[1].name, None)))
                            return True
                        return False
                else:
                    def can_reach(state, ent=ent, step=step, rule=rule) -> bool:
                        if rule(state):
                            path = state.path
                            if ent not in path:
                                path[ent] = (step[0], path.get(step[1], (step[1].name, None)))
                            return True
                        return False
                ent.can_reach = can_reach

        # Another world may still change our rules (SlotLock wraps the origin exits and
        # locations once every world's rules are set). A shortcut was built from the
        # rules as they are now, so the first changed entrance drops all of them and
        # every can_reach is the stock one again, which reads the live rules. A changed
        # location rule drops only its own shortcut (LibrarianLocation.__setattr__), but
        # an always-open region also stops being open when an entrance changes.
        def drop_shortcuts() -> None:
            for ent in self.multiworld.get_entrances(p):
                ent.__dict__.pop("can_reach", None)
                ent.__dict__.pop("on_rule_change", None)
            for loc in self.multiworld.get_locations(p):
                loc.__dict__.pop("can_reach", None)

        for ent in self.multiworld.get_entrances(p):
            ent.on_rule_change = drop_shortcuts

    def _set_rules_by_mode(self) -> None:
        # opt-in: book_sanity / per-series items use separate rules paths so the
        # (default) grouped path below stays untouched.
        if self.random_bundle:
            self._set_rules_bundle()
            return
        if self.book_sanity:
            self._set_rules_book()
            return
        if self.individual:
            self._set_rules_individual()
            return
        mw = self.multiworld
        p = self.player
        per_unlock = self._ut_opt("series_per_unlock", self.options.series_per_unlock)
        active_sections = self.active_sections
        series_req = self.series_req
        shelf_req = self.shelf_req

        # Precomputed lookup tables — fill_restrictive invokes access
        # rules millions of times; hoisting these out is the biggest
        # wall-clock generation win. Each table replaces a per-call op:
        #   shelf_names[sid]         — pre-formatted unlock-item strings
        #   section_series_reqs[sid] — tuple of series_req values in order
        #   section_row_reqs[sid]    — (shelf_n, series_n) per series;
        #                              powers feasible_rows
        #   floor_sections[fn]       — pre-bucketed by floor
        shelf_names = {sec.id: self._section_gate(sec)[0] for sec in active_sections}
        section_series_reqs = {
            sec.id: tuple(series_req[s.name] for s in sec.series)
            for sec in active_sections
        }
        # Under "whole" a section is one item, so every row in it needs one copy and the
        # table below only has to model 0 or 1 -- the same shape, one bookcase wide.
        section_groups = {sec.id: frozenset(section_series_reqs[sec.id])
                          for sec in active_sections}
        sgroups_key = self._sgroups_key
        empty: frozenset = frozenset()
        # group index -> (gate item, gate count, volumes) per series it opens
        group_series: dict[int, list[tuple[str, int, int]]] = {}
        for sec in active_sections:
            for ser in sec.series:
                gname, gn = self._shelf_gate(sec.id, ser.name)
                group_series.setdefault(series_req[ser.name], []).append((gname, gn, ser.volumes))
        # How many copies of the gate item a section can absorb: its bookcase count when
        # they arrive one at a time, one when the whole section is a single item.
        section_caps = {sec.id: self._section_gate(sec)[1] for sec in active_sections}
        floor_sections: dict[int, list] = {}
        for sec in active_sections:
            floor_sections.setdefault(sec.floor, []).append(sec)

        # Precomputed 2D reachable-rows table per section.
        # section_reach[sid][shelf_count][series_count] = rows in that
        # section reachable given that many shelf/series unlocks. Clamps
        # the indices so out-of-range counts cap at the table edges.
        #
        # Lets feasible_rows do one prog_items dict read per section + a
        # 2D list lookup — ~62 dict ops total, no string formatting, no
        # state.count calls. Level-up + row-completion rules fire ~250x
        # per state during fill sweeps, so the precompute pays for itself.
        # Helper: state-only check for "section X is fully cleared"
        # — every bookcase opened (= bookcase_count shelf unlocks for X),
        # every series in X unlocked.
        # Hoist series-count read outside the inner all(): fill calls this
        # rule a LOT during sweeps; saving N-1 state lookups per call adds
        # up across a multi-player generation.
        def section_done(state, sec) -> bool:
            if not state.has(shelf_names[sec.id], p, section_caps[sec.id]):
                return False
            return section_groups[sec.id] <= (state.__dict__.get(sgroups_key) or empty)

        # How many distinct rows can the player FINISH right now? Powered
        # by section_reach — O(active sections) direct-dict lookups, no
        # state.count calls, no string formatting. Reads prog_items
        # directly to skip state.count's two-dict-lookup overhead.
        #
        # feasible_rows is called by 96 separate access rules (50 row-
        # completion + 45 level-up + 1 goal). When fill evaluates these
        # against the same state in sequence, recomputing 96x is wasted.
        # We cache the result on the state object itself under a unique
        # attr name; marker = (series_count, sum of shelf counts). Any
        # tracked-item increment invalidates the marker, so stale reads
        # are impossible. State.copy() carries the attribute, and new
        # states post-collect get a different marker → refresh.
        # Rows and books the state can shelve: walk the held groups, count the series
        # whose bookcase is open. Cached on the state under a marker of the held set and
        # the shelf counts, the way the old prefix table was; the table cannot express a
        # held SET, and numbered bundles arrive in any order.
        cache_attr = f"_librarian_feasible_{p}"
        stamp_key = self._stamp_key

        def _feasible(state) -> tuple[int, int]:
            # Keyed on the change stamp (bumped by every collect/remove of this player's
            # items): O(1), where comparing the held set is O(n) per rung.
            sd = state.__dict__
            marker = sd.get(stamp_key, 0)
            cached = sd.get(cache_attr)
            if cached is not None and cached[0] == marker:
                return cached[1]
            prog = state.prog_items[p]
            held = sd.get(sgroups_key) or empty
            rows = books = 0
            for k in held:
                for gname, gn, vols in group_series.get(k, ()):
                    if gn == 0 or prog[gname] >= gn:
                        rows += 1
                        books += vols
            state.__dict__[cache_attr] = (marker, (rows, books))
            return rows, books

        def feasible_rows(state) -> int:
            return _feasible(state)[0]

        def feasible_books(state) -> int:
            return _feasible(state)[1]


        def row_rule(sec, ser):
            sname, sn = self._shelf_gate(sec.id, ser.name)
            gitem, gcount = self._series_group_req(series_req[ser.name])
            rule = lambda state, sname=sname, sn=sn, gi=gitem, gc=gcount: (
                (prog := state.prog_items[p]).get(sname, 0) >= sn and prog.get(gi, 0) >= gc)
            rule.needs = ((sname, sn), (gitem, gcount))
            return rule

        def book_rule(sec, ser, _ch):
            return row_rule(sec, ser)

        self._apply_check_locations(row_rule, book_rule, feasible_books)

        # Section region access — gated by ≥1 Progressive Shelf Unlock for X.
        # Capture the precomputed shelf-unlock name string in the lambda
        # closure so the rule doesn't re-format the section id every call.
        for k in sorted(group_series):
            try:
                ent = mw.get_entrance(f"Open Series Bundle {k}", p)
            except KeyError:
                continue          # count mode has no per-row or per-book locations
            gitem, gcount = self._series_group_req(k)
            ent.access_rule = (
                lambda state, gi=gitem, gc=gcount: state.prog_items[p].get(gi, 0) >= gc)
            ent.access_rule.need = (gitem, gcount)
        for section in active_sections:
            entrance = mw.get_entrance(f"Open Section {section.id}", p)
            entrance.access_rule = (
                lambda state, sname=shelf_names[section.id]:
                state.has(sname, p, 1)
            )

            # Section completion: state-only check (no can_reach recursion)
            sec_loc = mw.get_location(section_completion_name(section.id), p)
            sec_loc.access_rule = (
                lambda state, sec=section: section_done(state, sec)
            )

        # Floor completions — only the active floor(s) were created in
        # create_regions, so iterate those. The pre-bucketed floor_sections,
        # shelf_names and section_series_reqs cut per-section work in the
        # rule to one state.has + one tuple iteration.
        for floor_n, sections_in_floor in floor_sections.items():
            floor_loc = mw.get_location(f"Floor {floor_n} Complete", p)

            def make_floor_rule(secs):
                def rule(state):
                    held = state.__dict__.get(sgroups_key) or empty
                    for s in secs:
                        if not state.has(shelf_names[s.id], p, section_caps[s.id]):
                            return False
                        if not section_groups[s.id] <= held:
                            return False
                    return True
                return rule
            floor_loc.access_rule = make_floor_rule(sections_in_floor)

        # Minor Magic abilities are NOT AP items — the player gets each
        # ability natively from the chest it's stored in. The chest opening
        # is tracked as a location check, but no AP prereq is needed (the
        # in-game key chain gates which chests are reachable when).

        # Level-up access rules — only for level-up locations that were actually
        # created (create_regions drops ones beyond max_reachable_rows). Gate is
        # feasible_rows(state) >= XP_CURVE[N-1]; magic never gates a level-up
        # (feasible_rows never modelled magic).
        max_rows = self.max_reachable_rows
        for level_n in range(1, data.MAX_PLAYER_LEVEL + 1):
            if data.XP_CURVE[level_n - 1] > max_rows:
                continue  # location was not created
            rows_needed = data.XP_CURVE[level_n - 1]
            loc = mw.get_location(f"Reached Level {level_n}", p)
            loc.access_rule = (
                lambda state, n=rows_needed: feasible_rows(state) >= n
            )

        # Book-placement milestones were dropped (see create_regions); no
        # access_rule loop needed here.

        # Row-completion milestones. Each fires when the player has
        # correctly completed N total rows. Reachable when feasible_rows
        # (the same per-series item-availability check we already use)
        # is at least N. feasible_rows is cached, so the 200 rules share
        # one underlying computation per state.
        if self._keep_row_completions():
            for thresh in ROW_COMPLETION_THRESHOLDS:
                if thresh > max_rows:
                    continue  # location was not created
                loc = mw.get_location(f"Complete {thresh} Rows", p)
                loc.access_rule = (
                    lambda state, n=thresh: feasible_rows(state) >= n
                )

        # All four chest openings (Crimson, Emerald, Azure, Golden) have
        # no AP rules — the in-game key/chest progression gates them
        # naturally.

        # Goal: state-only checks. The access rule expresses "logically
        # reachable" — what items the player must have received before AP
        # generation considers the goal achievable. The actual goal-fire
        # is in the Lua client based on the row threshold sent in slot_data.
        goal = mw.get_location(GOAL_LOCATION_NAME, p)
        goal_value = self.goal_value
        if goal_value == self.options.goal.option_custom:
            # Counted the way this seed checks: rows under check_mode series, books
            # otherwise. Both counters are exact, so neither needs a conversion.
            if self.check_by_series:
                threshold = self._custom_goal_count(False)
                goal.access_rule = (
                    lambda state, n=threshold: feasible_rows(state) >= n)
            else:
                threshold = self._custom_goal_count(True)
                goal.access_rule = (
                    lambda state, n=threshold: feasible_books(state) >= n)
        else:
            # full / floor_1 / floor_2 all require every active section
            # to be cleared. For floor goals, active_sections is already
            # filtered to that floor; for full it's all 31 sections.
            # Inlined for the same reason as the floor rule: read
            # series-unlock count once per rule call rather than per
            # section (saves 30 lookups on full goal).
            def goal_rule(state):
                held = state.__dict__.get(sgroups_key) or empty
                for s in active_sections:
                    if not state.has(shelf_names[s.id], p, section_caps[s.id]):
                        return False
                    if not section_groups[s.id] <= held:
                        return False
                return True
            goal.access_rule = goal_rule

        mw.completion_condition[p] = lambda state: state.has(VICTORY_ITEM_NAME, p)

    # ------------------------------------------------------------------
    # fill_slot_data — sent to the Lua client at slot-connect time
    # ------------------------------------------------------------------

    # ------------------------------------------------------------------
    # Universal Tracker: /get_logical_path <location>
    # ------------------------------------------------------------------

    def get_logical_path(self, dest_name: str, state) -> list | None:
        """Answer "which unlock has this book in it" for the tracker.

        UT calls this before walking regions. For a book or row check it names the
        bundle (or series unlock) that carries it, says whether that is in hand, and
        what the bookcase still needs; anything else returns None so UT falls back to
        its own path walk."""
        try:
            loc = self.multiworld.get_location(dest_name, self.player)
        except KeyError:
            return None
        name = loc.name
        if name.startswith("Book: "):
            head, vol = name[6:].rsplit(" Vol ", 1)
            sid, series = head.split(" - ", 1)
            chapter = int(vol) - 1
        elif name.startswith("Shelf: "):
            sid, series = name[7:].split(" - ", 1)
            chapter = None
        else:
            return None
        sec = next((x for x in self.active_sections if x.id == sid), None)
        ser = next((x for x in sec.series if data.display_name(x.name) == series), None) if sec else None
        if ser is None:
            return None
        prog = state.prog_items[self.player]

        def ordinal(k: int) -> str:
            suf = "th" if 10 <= k % 100 <= 20 else {1: "st", 2: "nd", 3: "rd"}.get(k % 10, "th")
            return f"{k}{suf}"

        lines: list[str] = []
        if self.random_bundle:
            per = getattr(self, "books_per_bundle_effective", None) or max(
                1, self._ut_opt("books_per_bundle", self.options.books_per_bundle))
            pos = {bname: i for i, bname in enumerate(self.book_order)}
            chapters = [chapter] if chapter is not None else list(range(ser.volumes))
            ks = sorted({pos[book_item_name(series, ch)] // per + 1
                         for ch in chapters if book_item_name(series, ch) in pos})
            for k in ks:
                item, n = self._book_bundle_req(k)
                if self.numbered_book_bundles:
                    have = prog[item] >= 1
                    lines.append(f"{item}: {'in hand' if have else 'not yet received'}")
                else:
                    held = prog[item]
                    lines.append(f"the {ordinal(k)} {item}: you hold {held}"
                                 + ("" if held >= k else f", {k - held} more to go"))
        elif self.individual:
            item = series_unlock_item_name(series)
            lines.append(f"{item}: {'in hand' if prog[item] >= 1 else 'not yet received'}")
        elif self.book_sanity:
            chapters = [chapter] if chapter is not None else list(range(ser.volumes))
            for ch in chapters:
                item = book_item_name(series, ch)
                lines.append(f"{item}: {'in hand' if prog[item] >= 1 else 'not yet received'}")
        else:
            k = self.series_req.get(series)
            if k is None:
                return None
            item, n = self._series_group_req(k)
            if self.distinct_bundles:
                lines.append(f"{item}: {'in hand' if prog[item] >= 1 else 'not yet received'}")
            else:
                held = prog[item]
                lines.append(f"the {ordinal(k)} {item}: you hold {held}"
                             + ("" if held >= k else f", {k - held} more to go"))
        gname, gn = self._shelf_gate(sid, series)
        if gn > 0:
            held = prog[gname]
            lines.append(f"bookcase: {gname} x{gn} (you hold {held})")
        else:
            lines.append("bookcase: open from the start")
        reach = loc.can_reach(state)
        text = (f"{name} -- {'in logic now' if reach else 'not in logic yet'}. "
                + "; ".join(lines) + ".")
        return [{"text": text}]

    def fill_slot_data(self) -> dict[str, Any]:
        # (section_id|series_name) → location_id. Lua resolves the AP
        # location when FinishRow fires for a particular series. Active
        # sections only — floor goals exclude the other floor entirely.
        row_location_map: dict[str, int] = {}
        # series_name → bookcase index. Lua gates book unwarding so a book
        # is pickable only when BOTH its series is received and its
        # bookcase is open.
        shelf_req_map: dict[str, int] = {}
        # section_id → location id for "Section Complete: <id> (<name>)".
        # Lua fires when every row in the section is complete. Active
        # sections only — floor goals exclude the other floor's sections.
        section_location_map: dict[str, int] = {}
        for section in self.active_sections:
            for series in section.series:
                loc_name = f"Shelf: {section.id} - {data.display_name(series.name)}"
                loc_id = self.location_name_to_id.get(loc_name)
                if loc_id is not None:
                    row_location_map[f"{section.id}|{series.name}"] = loc_id
                shelf_req_map[series.name] = self.shelf_req[(section.id, series.name)]
            sec_loc_name = section_completion_name(section.id)
            sec_loc_id = self.location_name_to_id.get(sec_loc_name)
            if sec_loc_id is not None:
                section_location_map[section.id] = sec_loc_id

        # str(floor) → location id for "Floor N Complete". Lua fires when
        # every row in the floor's active sections is complete. Only
        # active-goal floors. Keys stringified to match convention and
        # avoid the JSON-roundtrip "int keys become strings" Lua quirk.
        floor_location_map: dict[str, int] = {}
        active_floors_set = {s.floor for s in self.active_sections}
        for floor_n in sorted(active_floors_set):
            floor_loc_name = f"Floor {floor_n} Complete"
            floor_loc_id = self.location_name_to_id.get(floor_loc_name)
            if floor_loc_id is not None:
                floor_location_map[str(floor_n)] = floor_loc_id

        # Row count at which Lua should fire the goal. Floor goals fire
        # when their floor's section count is met (Lua tracks rows
        # globally; pool filtering to one floor makes those the only
        # checks anyway). Custom uses the player-chosen count. Full lets
        # the game's natural EndGame trigger fire.
        goal_value = int(self.goal_value)
        if goal_value == self.options.goal.option_floor_1:
            goal_row_threshold = sum(s.shelf_count for s in data.SECTIONS if s.floor == 1)
        elif goal_value == self.options.goal.option_floor_2:
            goal_row_threshold = sum(s.shelf_count for s in data.SECTIONS if s.floor == 2)
        elif goal_value == self.options.goal.option_custom:
            goal_row_threshold = self.options.custom_goal_row_count.value
        else:  # option_full
            # Lua does not pre-fire for full; EndGame fires when player walks the final door.
            goal_row_threshold = sum(s.shelf_count for s in data.SECTIONS)

        # BookSanity (book_sanity) maps. Keyed by "<series_name>|<chapter>", NOT
        # by AssetIdx: the apworld's asset index (ALL_SERIES order) need not match
        # the game's in-actor AssetIdx, but the SERIES NAME does (the client
        # resolves an actor's game-AssetIdx -> series name via _asset_to_series,
        # exactly as the row checks do). Empty when book_sanity is off.
        #   book_location_map["<series>|<chapter>"] -> AP location id: fired when
        #     that book is placed correctly.
        #   book_item_to_book["Book: <series> Vol N"] -> [series, chapter]: the
        #     book the client un-hides when it receives the item.
        book_location_map: dict[str, int] = {}
        book_item_to_book: dict[str, list] = {}
        book_completion_map: dict[str, int] = {}
        goal_book_threshold = 0
        # The name->book map is needed by any mode that hands out books, even when books
        # are not what gets checked: bundle mode still has to know which books a bundle
        # un-wards. The location map is not -- location_name_to_id is the whole game's
        # static table, so it answers for locations this seed never created.
        goal_counts_books = not self.check_by_series
        if goal_counts_books:
            # Whatever the seed checks, the goal is counted the same way, so every by-book
            # and by-count seed needs this threshold -- not just the booksanity ones.
            if goal_value == self.options.goal.option_floor_1:
                goal_book_threshold = sum(
                    s.volume_count for s in data.SECTIONS if s.floor == 1)
            elif goal_value == self.options.goal.option_floor_2:
                goal_book_threshold = sum(
                    s.volume_count for s in data.SECTIONS if s.floor == 2)
            elif goal_value == self.options.goal.option_custom:
                goal_book_threshold = min(
                    self.options.custom_goal_book_count.value,
                    sum(s.volume_count for s in data.SECTIONS))
            else:
                goal_book_threshold = sum(s.volume_count for s in data.SECTIONS)
        if self.book_checks or self.random_bundle or self.book_sanity:
            active_sids = self.active_section_ids
            for (asset_idx, chapter, sid, series_name) in data.ALL_BOOKS:
                if sid not in active_sids:
                    continue
                if self.book_checks:
                    loc_id = self.location_name_to_id.get(
                        _book_name(sid, series_name, chapter))
                    if loc_id is not None:
                        book_location_map[f"{series_name}|{chapter}"] = loc_id
                book_item_to_book[book_item_name(series_name, chapter)] = \
                    [series_name, chapter]
            max_books = self.max_reachable_books
            for thresh in (BOOK_COMPLETION_THRESHOLDS if self.book_checks else ()):
                if thresh <= max_books:
                    bc_id = self.location_name_to_id.get(f"Correctly shelve {thresh} books")
                    if bc_id is not None:
                        book_completion_map[str(thresh)] = bc_id

        return {
            # Build label sent to the Lua client (matches main.lua MOD_VERSION); Lua
            # parses only the numeric X.Y.Z for its warding-rule gate, any pre-release
            # suffix is informational. NOT the AP world version -- that one
            # (archipelago.json:world_version) must be clean semver so AP can parse it
            # for YAML `requires: game:` checks (a suffix there reads as 0.0.0).
            "version": "3.0.5",
            "goal": goal_value,
            # Row count at which the Lua client should send STATUS_GOAL.
            # Ignored for the "full" goal (the game's EndGame fires it).
            "goal_row_threshold": goal_row_threshold,
            # Seed identifier — Lua uses this to isolate the in-game save slot
            # so each AP seed has its own Sav_AP_<seed>_<slot>.sav file.
            "seed": str(self.multiworld.seed_name),
            # Which sections this seed actually contains. Informational for the floor and
            # full goals (derivable from `goal`), load-bearing for custom: that set is a
            # seeded roll, so a UT re-gen has no other way to reproduce it.
            "active_sections": sorted(self.active_section_ids),
            "starting_section": self.starting_section,
            "starting_section_b": self.starting_section_b,
            "starting_series": self.starting_series,
            # booksanity: the individual books precollected at start (random subset;
            # count = sum of starting_series_count rolled 3/5/10 sizes). Empty for
            # other modes. Emitted so Universal Tracker can reconstruct the seed.
            "starting_books": self.starting_book_names,
            "starting_series_count": self.options.starting_series_count.value,
            # random_book_bundle: the client turns bundle count x books_per_bundle into
            # unlocked books by walking book_order, so both must ride slot_data. book_order
            # is a seeded roll and cannot be re-derived by a tracker re-gen.
            "random_bundle": int(self.random_bundle),
            "check_by_series": int(self.check_by_series),
            "check_by_count": int(self.check_by_count),
            "count_ticks": self.count_ticks if self.check_by_count else [],
            # str(tick) -> AP location id. The ticks alone are just numbers; the client
            # needs the ids to send, the same way row_location_map serves row checks.
            "count_location_map": ({
                str(n): self.location_name_to_id[f"Shelved {n} Books"]
                for n in self.count_ticks
                if f"Shelved {n} Books" in self.location_name_to_id
            } if self.check_by_count else {}),
            "books_per_bundle": getattr(self, "books_per_bundle_effective", None)
                                or self.options.books_per_bundle.value,
            "book_order": self.book_order if self.random_bundle else [],
            # Rides slot_data for the same reason the two above do: a tracker re-gen sees
            # option defaults, and guessing this one wrong changes how many unlocks it
            # thinks the pool holds.
            "spare_book_item_percent": self.options.spare_book_item_percent.value,
            "spare_shelf_items": self.options.spare_shelf_items.value,
            "series_per_unlock": self.options.series_per_unlock.value,
            # 1: unlocks are numbered items (Series Bundle k / Book Bundle k). Absent or 0:
            # copies of one name, the shape before 3.0.0 beta 2.
            "bundle_items": 1 if self.distinct_bundles else 0,
            "numbered_books": 1 if self.numbered_book_bundles else 0,
            "series_order": self.series_order,
            # Derived from unlock_mode for the Lua client (unchanged contract).
            # When 1, each series is its own item and the client resolves an
            # unlocked series from series_item_to_series instead of the
            # series_order prefix. Empty map when off.
            "individual_series_items": int(self.individual),
            "series_item_to_series": (
                {series_unlock_item_name(s): s for s in self.series_order}
                if self.individual else {}
            ),
            "shelf_order": self.shelf_order,
            # Per-section bookcase counts. Sizes the per-section shelf-
            # unlock cap (excess Progressive Shelf Unlocks have no visible
            # effect). Active sections only; for floor goals, the other
            # floor's bookcases stay hidden in-game.
            "bookcase_counts": {s.id: s.bookcase_count for s in self.active_sections},
            # "<sid>|<series_name>" → AP location id.
            "row_location_map": row_location_map,
            # series_name → bookcase index needed for its row. Lua uses
            # this in Pass 1 of book-warding to require BOTH series unlock
            # AND its bookcase open before a book becomes pickable. Only
            # consulted when only_unward_shelfable_books=1.
            "shelf_req_map": shelf_req_map,
            # section_id → AP location id for "Section Complete". Lua
            # fires when every row in the section is complete. May be
            # absent on old seeds; Lua treats a missing key as "no
            # section-completion firing".
            "section_location_map": section_location_map,
            # str(floor) → AP location id for "Floor N Complete". Lua
            # fires when every row in the floor's active sections is
            # complete. Active-goal floors only. May be absent on old
            # seeds; Lua falls back to a static FLOOR_IDX constant.
            "floor_location_map": floor_location_map,
            # Toggle: when 1, Lua wards a book unless BOTH its series and
            # its bookcase are unlocked. When 0 (default), only series
            # unlock matters.
            "only_unward_shelfable_books": int(self.options.only_unward_shelfable_books.value),
            # We don't create book-placement milestone locations (see
            # create_regions), so this ships empty and Lua's milestone-fire
            # loop is a no-op. The key is kept (empty, not dropped) so the
            # Lua-side counter infrastructure still parses it.
            "milestone_thresholds": [],
            # Lua tracks correctly-completed rows and fires each threshold.
            "row_completion_thresholds": (
                list(ROW_COMPLETION_THRESHOLDS) if self._keep_row_completions() else []),
            # Turns on the client skill-tuning system: Mastery items extend a maxed skill along
            # the game's curve, Fatigue traps hit a skill with a timed debuff. All modes.
            "attunement": 1,
            # Turns on the client book-capacity system: "+2/+3 Book Capacity" items re-apply the
            # game's bag grants each load (capacity resets past 15). All modes.
            "bag_capacity": 1,
            # Locked-series book appearance, from the BookVisibility option.
            # "hidden" (default) = invisible + non-grabbable; "stacks" =
            # visible-but-non-grabbable (collision off, walk through). The Lua
            # client gates ALL hiding on this == "hidden"; in "stacks" it only
            # disables collision, so none of the hide-path edge cases apply.
            "book_visibility": self.options.book_visibility.current_key,
            # BookSanity. When 1, every book is its own item AND check.
            # The client fires book_location_map["<AssetIdx>|<Chapter>"] when
            # that book is placed correctly, un-hides book_item_to_book[<item>]
            # on receiving a book item, and fires book_completion_map on the
            # cumulative correctly-placed-book count. Empty maps when off.
            "book_sanity": int(self.book_sanity),
            "book_location_map": book_location_map,
            "book_item_to_book": book_item_to_book,
            "book_completion_map": book_completion_map,
            "book_completion_thresholds": (
                [t for t in BOOK_COMPLETION_THRESHOLDS
                 if t <= self.max_reachable_books]
                if self.book_checks else []),
            # Book count at which the client sends STATUS_GOAL (floor goals);
            # 0/full lets the game's EndGame fire it.
            "goal_book_threshold": goal_book_threshold,
            # Which threshold the client should fire the goal from. The check mode
            # decides it now, so book_sanity no longer answers the question.
            "goal_counts_books": int(goal_counts_books),
            # Options hold defaults on a tracker re-gen, so this has to ride slot_data
            # or the tracker rebuilds the seed with the bookcases gated the wrong way.
            "bookcase_unlocks": int(self.bookcase_unlocks),
            "magic_skills_enabled": list(self.enabled_skills),
            # section id -> how many bookcases one unlock item opens. 1 under the
            # progressive mode, the whole section under "whole"; the client cannot
            # tell the two apart from the item name alone.
            "bookcases_per_unlock": {
                s.id: (s.bookcase_count
                       if self.bookcase_unlocks
                       == self.options.bookcase_unlocks.option_whole else 1)
                for s in self.active_sections
            },
        }
