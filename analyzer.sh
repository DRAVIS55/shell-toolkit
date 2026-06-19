#!/usr/bin/env bash
# =============================================================================
#  University Timetable Feasibility Analyzer  v2.0
#  Place this file in the same directory as manage.py
#  Usage: ./analyzer.sh [--semester 1|2] [--no-browser]
#
#  FEATURES:
#   ✔ Detects duplicate course codes (COSC201 / COSC 201 / cosc201 / COSC201_D)
#   ✔ Groups cohorts by program × year × semester (uses ProgramCourse)
#   ✔ Elective / SelectionGroup awareness: only 1 course per group counts
#   ✔ Shows "X out of Y courses the scheduler needs to place" after dedup
#   ✔ Cross-program shared-course collision detection
#   ✔ Lecturer overload analysis (per slot across all cohorts)
#   ✔ Venue capacity & building summary
#   ✔ Per-cohort feasibility verdict + score
#   ✔ Uses ProgramEnrollment student counts when available
# =============================================================================

set -euo pipefail

# ── Colour helpers ────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

box() { echo -e "${CYAN}${BOLD}╔══════════════════════════════════════════════════════════════╗${RESET}"
        printf "${CYAN}${BOLD}║  %-60s║${RESET}\n" "$1"
        echo -e "${CYAN}${BOLD}╚══════════════════════════════════════════════════════════════╝${RESET}"; }

info()    { echo -e "  ${CYAN}▸${RESET} $*"; }
success() { echo -e "  ${GREEN}✔${RESET} $*"; }
warn()    { echo -e "  ${YELLOW}⚠${RESET}  $*"; }
err()     { echo -e "  ${RED}✖${RESET} $*" >&2; }

# ── Argument parsing ──────────────────────────────────────────────────────────
SEMESTER=""
OPEN_BROWSER=true
SHOW_HELP=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --semester) SEMESTER="$2"; shift 2 ;;
    --no-browser) OPEN_BROWSER=false; shift ;;
    -h|--help) SHOW_HELP=true; shift ;;
    *) err "Unknown argument: $1"; SHOW_HELP=true; shift ;;
  esac
done

if $SHOW_HELP; then
  echo "Usage: $(basename "$0") [--semester 1|2] [--no-browser]"
  echo "  --semester 1|2   filter to a specific semester (default: all)"
  echo "  --no-browser     generate report but do not open a browser"
  exit 0
fi

# ── Locate manage.py ─────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ ! -f "$SCRIPT_DIR/manage.py" ]]; then
  err "manage.py not found in $SCRIPT_DIR"
  err "Place analyzer.sh in the same folder as manage.py and retry."
  exit 1
fi

# ── Output paths ──────────────────────────────────────────────────────────────
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
OUTPUT_DIR="$SCRIPT_DIR/feasibility_reports"
mkdir -p "$OUTPUT_DIR"
JSON_FILE="$OUTPUT_DIR/feasibility_report_${TIMESTAMP}.json"
HTML_FILE="$OUTPUT_DIR/feasibility_report_${TIMESTAMP}.html"

# ── Python / Django detection ─────────────────────────────────────────────────
PYTHON="${PYTHON:-}"
for candidate in python3 python python3.13 python3.12 python3.11 python3.10; do
  if command -v "$candidate" &>/dev/null; then
    PYTHON="$candidate"; break
  fi
done

if [[ -z "$PYTHON" ]]; then
  err "No Python interpreter found. Install Python 3.9+ and try again."
  exit 1
fi

box "University Timetable Feasibility Analyzer v2.0"
echo
info "Working directory : $SCRIPT_DIR"
info "Python interpreter: $($PYTHON --version 2>&1)"
info "Output JSON       : $JSON_FILE"
info "Output HTML       : $HTML_FILE"
[[ -n "$SEMESTER" ]] && info "Filtering semester: $SEMESTER"
echo

# ── Step 1: Extract & analyse data from Django database ───────────────────────
echo -e "${BOLD}[1/3] Extracting and analysing data from Django database …${RESET}"

"$PYTHON" - <<PYEOF
import os, sys, json, re, traceback
from datetime import datetime, time as dtime
from collections import defaultdict

# ── Django bootstrap ──────────────────────────────────────────────────────────
sys.path.insert(0, r'$SCRIPT_DIR')

import glob
candidates = []
for f in glob.glob(r'$SCRIPT_DIR/**/settings.py', recursive=True) + \
          glob.glob(r'$SCRIPT_DIR/**/settings/*.py', recursive=True):
    mod = f.replace(r'$SCRIPT_DIR/', '').replace('/', '.').replace('\\\\', '.').replace('.py', '')
    candidates.append(mod)

settings_mod = os.environ.get('DJANGO_SETTINGS_MODULE', '')
if not settings_mod:
    for c in candidates:
        if 'settings' in c and 'test' not in c.lower():
            settings_mod = c
            break

if not settings_mod:
    print('ERROR: Could not auto-detect DJANGO_SETTINGS_MODULE.', file=sys.stderr)
    sys.exit(1)

os.environ.setdefault('DJANGO_SETTINGS_MODULE', settings_mod)

try:
    import django
    django.setup()
except Exception as e:
    print(f'ERROR: Django setup failed: {e}', file=sys.stderr)
    traceback.print_exc(file=sys.stderr)
    sys.exit(1)

from django.apps import apps

def get_model(app_label, model_name):
    try:
        return apps.get_model(app_label, model_name)
    except LookupError:
        return None

# ── Load models ───────────────────────────────────────────────────────────────
CourseAllocation  = get_model('course_allocation',  'CourseAllocation')
SelectionGroup    = get_model('course_allocation',  'SelectionGroup')
ProgramEnrollment = get_model('course_allocation',  'ProgramEnrollment')
ProgramCourse     = get_model('program_management', 'ProgramCourse')
Program           = get_model('program_management', 'Program')
Venue             = get_model('room_management',    'Venue')
Building          = get_model('room_management',    'Building')
LabVenue          = get_model('room_management',    'LabVenue')
Lecturer          = get_model('lecturer_portal',    'Lecturer')
Department        = get_model('department_management', 'Department')
Faculty           = get_model('faculty_management', 'Faculty')
SchedulerConfig   = get_model('timetable',          'SchedulerConfig')

SEMESTER_FILTER = '$SEMESTER'

# ─────────────────────────────────────────────────────────────────────────────
# UTILITY: Normalise course code for duplicate detection
# COSC 201 / COSC201 / cosc201 / COSC201_D / COSC201(A) → "COSC201"
# ─────────────────────────────────────────────────────────────────────────────
def norm_code(code: str) -> str:
    if not code:
        return ''
    c = code.strip().upper()
    # Remove spaces between letters and digits: "COSC 201" → "COSC201"
    c = re.sub(r'\s+', '', c)
    # Strip common suffixes: _D, _A, (A), (B), -A, -B, [A] at end
    c = re.sub(r'[_\-\(]?[A-Z]\)?$', '', c)
    c = re.sub(r'\([A-Z]\)$', '', c)
    # Strip trailing letters that look like section codes: COSC201B → COSC201
    # But keep codes like COMS101 (end digit = last digit of full code)
    c = re.sub(r'(\d{3,4})[A-Z]+$', r'\1', c)
    return c

# ─────────────────────────────────────────────────────────────────────────────
# SCHEDULER CONFIGURATION
# ─────────────────────────────────────────────────────────────────────────────
cfg_start = dtime(7, 0)
cfg_end   = dtime(19, 0)
cfg_slot  = 3
cfg_days  = 5
cfg_days_list = ['Monday','Tuesday','Wednesday','Thursday','Friday']

if SchedulerConfig:
    try:
        cfg = SchedulerConfig.objects.first()
        if cfg:
            cfg_start = getattr(cfg, 'start_time', cfg_start)
            cfg_end   = getattr(cfg, 'end_time',   cfg_end)
            cfg_slot  = int(getattr(cfg, 'slot_size', cfg_slot) or cfg_slot)
    except Exception:
        pass

def count_slots(start, end, slot_hours):
    total_min = (end.hour * 60 + end.minute) - (start.hour * 60 + start.minute)
    return max(1, total_min // (slot_hours * 60))

slots_per_day = count_slots(cfg_start, cfg_end, cfg_slot)
total_slots   = slots_per_day * cfg_days

config_info = {
    'start_time'   : cfg_start.strftime('%H:%M'),
    'end_time'     : cfg_end.strftime('%H:%M'),
    'slot_size_hrs': cfg_slot,
    'slots_per_day': slots_per_day,
    'days_per_week': cfg_days,
    'total_slots'  : total_slots,
    'days'         : cfg_days_list,
}

# ─────────────────────────────────────────────────────────────────────────────
# VENUE DATA
# ─────────────────────────────────────────────────────────────────────────────
venues_data  = []
total_capacity = 0

if Venue:
    try:
        for v in Venue.objects.select_related('building', 'building__faculty').all():
            cap = int(v.capacity or 0)
            building_name = str(v.building) if v.building else 'Unknown Building'
            venues_data.append({
                'id'       : v.pk,
                'name'     : str(v),
                'code'     : v.code,
                'capacity' : cap,
                'building' : building_name,
                'is_lab'   : v.is_workshop,
                'is_specialized': v.is_specialized,
            })
            total_capacity += cap
    except Exception as e:
        print(f'  ⚠ Venue query error: {e}')

lab_venues_data = []
if LabVenue:
    try:
        for lv in LabVenue.objects.all():
            lab_venues_data.append({
                'id': lv.pk, 'code': lv.code,
                'capacity': int(lv.capacity or 0),
                'is_lab': True, 'building': 'Lab',
            })
    except Exception as e:
        print(f'  ⚠ LabVenue query error: {e}')

total_seat_slots = total_capacity * total_slots
non_lab_venues   = [v for v in venues_data if not v['is_lab']]

# ─────────────────────────────────────────────────────────────────────────────
# PROGRAM ENROLLMENT (for student counts per year/semester)
# ─────────────────────────────────────────────────────────────────────────────
enrollment_map = {}   # (program_id, year, semester) → num_students
if ProgramEnrollment:
    try:
        for pe in ProgramEnrollment.objects.select_related('program').all():
            key = (pe.program_id, pe.year, pe.semester)
            enrollment_map[key] = max(
                enrollment_map.get(key, 0),
                pe.number_of_students
            )
    except Exception as e:
        print(f'  ⚠ ProgramEnrollment query error: {e}')

# ─────────────────────────────────────────────────────────────────────────────
# SELECTION GROUPS (electives)
# ─────────────────────────────────────────────────────────────────────────────
# Map: allocation_id → selection_group_id (primary_group FK)
sg_for_alloc = {}
sg_names     = {}   # sg_id → name
if SelectionGroup:
    try:
        for sg in SelectionGroup.objects.prefetch_related('courses', 'primary_allocations').all():
            sg_names[sg.pk] = sg.name
            # primary_allocations: CourseAllocations with selection_group FK = sg
            for alloc in sg.primary_allocations.all():
                sg_for_alloc[alloc.pk] = sg.pk
            # also check the M2M courses field
            for alloc in sg.courses.all():
                if alloc.pk not in sg_for_alloc:
                    sg_for_alloc[alloc.pk] = sg.pk
    except Exception as e:
        print(f'  ⚠ SelectionGroup query error: {e}')

# ─────────────────────────────────────────────────────────────────────────────
# COURSE ALLOCATIONS
# ─────────────────────────────────────────────────────────────────────────────
allocations_qs = []
if CourseAllocation:
    try:
        qs = CourseAllocation.objects.select_related(
            'program', 'lecturer', 'department',
            'program_course',
            'program__department',
            'program__department__faculty',
            'selection_group',
        ).filter(submitted_to_tt=True)

        if SEMESTER_FILTER:
            # Filter by semester via program_course if available
            try:
                qs = qs.filter(program_course__semester=int(SEMESTER_FILTER))
            except Exception:
                pass

        allocations_qs = list(qs)
    except Exception as e:
        print(f'  ⚠ CourseAllocation query error: {e}')
        try:
            allocations_qs = list(CourseAllocation.objects.select_related(
                'program', 'lecturer', 'department', 'program_course').all())
        except Exception as e2:
            print(f'  ✖ Fatal: {e2}')

# ─────────────────────────────────────────────────────────────────────────────
# DUPLICATE DETECTION
# ─────────────────────────────────────────────────────────────────────────────
# Within the same (program, year, semester), find codes that normalise to same
# Also detect the same normalised code appearing in multiple programs

norm_to_alloc_ids = defaultdict(list)   # norm_code → [alloc_id, ...]
duplicate_groups  = []                  # list of {norm_code, variants: [{id,code,program,year}]}

# Build per-(prog, year, sem) norm code map
prog_year_sem_norms = defaultdict(lambda: defaultdict(list))
# key: (prog_id, year, sem) → norm_code → [alloc_ids]

for alloc in allocations_qs:
    raw  = alloc.course_code or ''
    nc   = norm_code(raw)
    prog_id = alloc.program_id or 0

    # year/semester from ProgramCourse if linked, else fallback
    year = 1; sem = 1
    if alloc.program_course:
        year = alloc.program_course.year or 1
        sem  = alloc.program_course.semester or 1
    else:
        # Try to infer year from course code
        m = re.search(r'\d{3,4}', raw)
        if m:
            d = m.group(0)
            y = int(d[0])
            if 1 <= y <= 6:
                year = y

    key = (prog_id, year, sem)
    prog_year_sem_norms[key][nc].append(alloc.pk)
    norm_to_alloc_ids[nc].append({'id': alloc.pk, 'raw': raw, 'prog': prog_id})

# Find per-cohort duplicates
dup_alloc_ids = set()   # alloc ids flagged as duplicates (keep first, skip rest)
dup_details   = {}      # norm_code → list of raw codes found

for key, norm_map in prog_year_sem_norms.items():
    for nc, ids in norm_map.items():
        if len(ids) > 1:
            # Look up raw codes
            raw_codes = []
            for alloc in allocations_qs:
                if alloc.pk in ids:
                    raw_codes.append(alloc.course_code or '')
            # Keep the first, flag rest as duplicates
            for aid in ids[1:]:
                dup_alloc_ids.add(aid)
            if nc not in dup_details:
                dup_details[nc] = []
            dup_details[nc].extend(raw_codes)

# Cross-program shared courses (same normalised code in ≥2 programs)
nc_to_programs = defaultdict(set)
for alloc in allocations_qs:
    if alloc.program_id:
        nc_to_programs[norm_code(alloc.course_code or '')].add(alloc.program_id)
shared_nc = {nc: list(progs) for nc, progs in nc_to_programs.items() if len(progs) > 1}

# ─────────────────────────────────────────────────────────────────────────────
# BUILD COHORT MAP  key: (program_id, program_name, year, semester)
# ─────────────────────────────────────────────────────────────────────────────
cohort_map   = {}
lecturer_map = {}

for alloc in allocations_qs:
    prog_name = str(alloc.program) if alloc.program else 'Unknown Program'
    prog_id   = alloc.program_id or 0

    year = 1; sem = 1
    if alloc.program_course:
        year = alloc.program_course.year or 1
        sem  = alloc.program_course.semester or 1
    else:
        m = re.search(r'\d{3,4}', alloc.course_code or '')
        if m:
            d = m.group(0)
            y = int(d[0])
            if 1 <= y <= 6:
                year = y

    key = (prog_id, prog_name, year, sem)

    # Get student count
    num_students = 0
    # 1. Try ProgramEnrollment
    enroll_key = (prog_id, year, sem)
    if enroll_key in enrollment_map:
        num_students = enrollment_map[enroll_key]
    # 2. Fall back to allocation's number_of_students
    if not num_students:
        num_students = int(alloc.number_of_students or 0)

    dept_name = str(alloc.department) if alloc.department else ''
    fac_name  = ''
    if alloc.program and hasattr(alloc.program, 'department') and alloc.program.department:
        dept = alloc.program.department
        if hasattr(dept, 'faculty') and dept.faculty:
            fac_name = str(dept.faculty)

    if key not in cohort_map:
        cohort_map[key] = {
            'program'       : prog_name,
            'program_id'    : prog_id,
            'year'          : year,
            'semester'      : sem,
            'department'    : dept_name,
            'faculty'       : fac_name,
            'num_students'  : num_students,
            'all_allocs'    : [],     # all allocation objects
            'selection_groups': defaultdict(list),  # sg_id → [alloc_ids]
            'lecturers'     : set(),
        }

    cohort = cohort_map[key]
    if num_students > cohort['num_students']:
        cohort['num_students'] = num_students
    cohort['all_allocs'].append(alloc)

    if alloc.lecturer:
        cohort['lecturers'].add(alloc.lecturer_id)
        lid = alloc.lecturer_id
        if lid not in lecturer_map:
            lecturer_map[lid] = {
                'id': lid, 'name': str(alloc.lecturer),
                'all_course_ids': set(), 'unique_norm_codes': set(),
                'cohorts': set(),
            }
        lecturer_map[lid]['all_course_ids'].add(alloc.pk)
        lecturer_map[lid]['unique_norm_codes'].add(norm_code(alloc.course_code or ''))
        lecturer_map[lid]['cohorts'].add(key)

    # Track selection groups
    sg_id = sg_for_alloc.get(alloc.pk)
    if sg_id:
        cohort['selection_groups'][sg_id].append(alloc.pk)

# ─────────────────────────────────────────────────────────────────────────────
# PER-COHORT: compute schedulable course count
# ─────────────────────────────────────────────────────────────────────────────
# Rules:
#  - Skip allocations flagged as duplicates (same norm_code in same cohort)
#  - SelectionGroup: only 1 slot needed per group (not 1 per course in group)
#  - is_elective without a group: counts individually
#  - Evening/Weekend courses: count but note separately
# ─────────────────────────────────────────────────────────────────────────────

cohort_results = []
warnings       = []

for key, cohort in cohort_map.items():
    all_allocs  = cohort['all_allocs']
    total_raw   = len(all_allocs)

    # --- Deduplicate within cohort ---
    seen_norms = set()
    deduped    = []
    dup_removed= []
    for alloc in all_allocs:
        nc = norm_code(alloc.course_code or '')
        if nc in seen_norms:
            dup_removed.append(alloc.course_code)
        else:
            seen_norms.add(nc)
            deduped.append(alloc)

    # --- Collapse SelectionGroups (only 1 slot per group needed) ---
    counted_sg  = set()
    evening_wknd= []
    schedulable = []  # allocs that need a unique slot
    elective_groups_counted = []

    for alloc in deduped:
        if getattr(alloc, 'is_evening_weekend', False):
            evening_wknd.append(alloc)
            continue  # evening/weekend handled separately
        sg_id = sg_for_alloc.get(alloc.pk)
        if sg_id:
            if sg_id not in counted_sg:
                counted_sg.add(sg_id)
                schedulable.append(alloc)
                elective_groups_counted.append({
                    'sg_id': sg_id,
                    'sg_name': sg_names.get(sg_id, f'Group {sg_id}'),
                    'representative': alloc.course_code,
                })
            # else: another option in same group — doesn't need extra slot
        else:
            schedulable.append(alloc)

    n_schedulable  = len(schedulable)
    n_evening      = len(evening_wknd)
    n_elective_grps= len(counted_sg)
    n_deduped      = len(dup_removed)
    n_students     = cohort['num_students']
    n_lecturers    = len(cohort['lecturers'])

    # --- Constraint 1: Slot sufficiency ---
    slot_ok      = n_schedulable <= total_slots
    slot_deficit = max(0, n_schedulable - total_slots)
    issues = []

    if not slot_ok:
        issues.append({
            'type': 'SLOT_OVERFLOW',
            'message': f'Needs {n_schedulable} slots but only {total_slots} available '
                       f'({slots_per_day}/day × {cfg_days} days)',
            'severity': 'HIGH',
        })
        warnings.append(f'{cohort["program"]} Y{key[2]}S{key[3]}: '
                        f'needs {n_schedulable} slots, only {total_slots} available')

    # --- Constraint 2: Venue capacity ---
    suitable_venues = [v for v in non_lab_venues if v['capacity'] >= n_students]
    if not suitable_venues and n_students > 0 and non_lab_venues:
        best = max(v['capacity'] for v in non_lab_venues)
        issues.append({
            'type': 'NO_SUITABLE_VENUE',
            'message': f'Cohort of {n_students} exceeds all venue capacities (largest: {best})',
            'severity': 'HIGH',
        })
        warnings.append(f'{cohort["program"]} Y{key[2]}S{key[3]}: '
                        f'no venue fits {n_students} students (max: {best})')
    elif not suitable_venues and n_students > 0 and not venues_data:
        issues.append({
            'type': 'NO_VENUE_DATA',
            'message': 'No venue data in database',
            'severity': 'LOW',
        })

    # --- Constraint 3: Lecturer overload ---
    for lid in cohort['lecturers']:
        lec = lecturer_map.get(lid, {})
        lec_unique = len(lec.get('unique_norm_codes', set()))
        if lec_unique > total_slots:
            issues.append({
                'type': 'LECTURER_OVERLOAD',
                'message': (f"Lecturer {lec.get('name','?')} has {lec_unique} unique courses "
                            f"but only {total_slots} slots"),
                'severity': 'MEDIUM',
            })

    # --- Constraint 4: Duplicates found ---
    if dup_removed:
        issues.append({
            'type': 'DUPLICATE_CODES',
            'message': f'{len(dup_removed)} duplicate code(s) removed: {", ".join(dup_removed[:5])}',
            'severity': 'LOW',
        })

    # --- Feasibility score ---
    high_issues = [i for i in issues if i['severity'] == 'HIGH']
    feasible    = len(high_issues) == 0
    score       = 100.0
    if not slot_ok:
        score -= 40 * (slot_deficit / max(n_schedulable, 1))
    if not suitable_venues and n_students > 0 and non_lab_venues:
        score -= 35
    score = max(0.0, min(100.0, score))

    # Build course list for display
    course_list = [{
        'id'      : a.pk,
        'code'    : a.course_code or '',
        'norm'    : norm_code(a.course_code or ''),
        'name'    : a.course_name or '',
        'is_elective': bool(getattr(a, 'is_elective', False)),
        'is_evening' : bool(getattr(a, 'is_evening_weekend', False)),
        'sg_id'   : sg_for_alloc.get(a.pk),
        'sg_name' : sg_names.get(sg_for_alloc.get(a.pk, 0), ''),
        'is_dup'  : a.pk in dup_alloc_ids,
        'lecturer': str(a.lecturer) if a.lecturer else 'Unassigned',
    } for a in all_allocs]

    cohort_results.append({
        'program'        : cohort['program'],
        'program_id'     : cohort['program_id'],
        'year'           : key[2],
        'semester'       : key[3],
        'department'     : cohort['department'],
        'faculty'        : cohort['faculty'],
        'num_students'   : n_students,
        'total_courses_raw': total_raw,
        'duplicates_removed': n_deduped,
        'elective_groups_collapsed': n_elective_grps,
        'evening_courses': n_evening,
        'courses_to_schedule': n_schedulable,
        'num_lecturers'  : n_lecturers,
        'slots_needed'   : n_schedulable,
        'slots_available': total_slots,
        'slot_ok'        : slot_ok,
        'suitable_venues': len(suitable_venues),
        'feasible'       : feasible,
        'score'          : round(score, 1),
        'issues'         : issues,
        'courses'        : course_list,
        'elective_groups': elective_groups_counted,
    })

cohort_results.sort(key=lambda x: (x['faculty'], x['department'], x['program'], x['year'], x['semester']))

# ─────────────────────────────────────────────────────────────────────────────
# LECTURER SUMMARY
# ─────────────────────────────────────────────────────────────────────────────
lecturer_results = []
for lid, lec in lecturer_map.items():
    n_unique = len(lec['unique_norm_codes'])
    n_raw    = len(lec['all_course_ids'])
    n_cohorts= len(lec['cohorts'])
    feasible = n_unique <= total_slots
    issues   = []
    if not feasible:
        issues.append({
            'type': 'LECTURER_OVERLOAD',
            'message': f'{n_unique} unique courses exceed {total_slots} available slots',
            'severity': 'HIGH',
        })
    lecturer_results.append({
        'name'          : lec['name'],
        'courses_raw'   : n_raw,
        'courses_unique': n_unique,
        'cohorts'       : n_cohorts,
        'feasible'      : feasible,
        'issues'        : issues,
    })
lecturer_results.sort(key=lambda x: -x['courses_unique'])

# ─────────────────────────────────────────────────────────────────────────────
# DUPLICATE COURSE REPORT
# ─────────────────────────────────────────────────────────────────────────────
dup_report = []
for nc, raws in dup_details.items():
    unique_raws = list(dict.fromkeys(raws))  # preserve order, deduplicate
    dup_report.append({'norm': nc, 'variants': unique_raws, 'count': len(unique_raws)})
dup_report.sort(key=lambda x: -x['count'])

# ─────────────────────────────────────────────────────────────────────────────
# SHARED COURSE REPORT (same code in ≥2 programs)
# ─────────────────────────────────────────────────────────────────────────────
shared_report = []
if shared_nc:
    prog_name_map = {}
    for alloc in allocations_qs:
        if alloc.program_id and alloc.program:
            prog_name_map[alloc.program_id] = str(alloc.program)
    for nc, prog_ids in list(shared_nc.items())[:30]:
        prog_names = [prog_name_map.get(pid, f'Program {pid}') for pid in prog_ids[:5]]
        shared_report.append({'norm': nc, 'programs': prog_names, 'count': len(prog_ids)})
shared_report.sort(key=lambda x: -x['count'])

# ─────────────────────────────────────────────────────────────────────────────
# GLOBAL SUMMARY
# ─────────────────────────────────────────────────────────────────────────────
n_total     = len(cohort_results)
n_feasible  = sum(1 for c in cohort_results if c['feasible'])
pct         = 100.0 * n_feasible / max(n_total, 1)

total_schedulable = sum(c['courses_to_schedule'] for c in cohort_results)
total_raw_allocs  = len(allocations_qs)
total_dups        = sum(c['duplicates_removed'] for c in cohort_results)
total_student_demand = sum(c['num_students'] * c['courses_to_schedule'] for c in cohort_results)
seat_deficit      = max(0, total_student_demand - total_seat_slots)

global_feasible = (pct >= 70 and seat_deficit == 0 and venues_data)

# Building map
building_map = defaultdict(lambda: {'venues': 0, 'capacity': 0})
for v in venues_data:
    b = v['building'] or 'Unknown Building'
    building_map[b]['venues']   += 1
    building_map[b]['capacity'] += v['capacity']
buildings_list = sorted(
    [{'name': k, 'venues': v['venues'], 'capacity': v['capacity']} for k, v in building_map.items()],
    key=lambda x: -x['capacity']
)

report = {
    'meta': {
        'generated_at'   : datetime.now().isoformat(),
        'semester_filter': '$SEMESTER' or 'all',
        'analyzer_version': '2.0',
    },
    'config': config_info,
    'summary': {
        'total_allocations_raw' : total_raw_allocs,
        'total_schedulable'     : total_schedulable,
        'total_duplicates_found': total_dups,
        'total_venues'          : len(venues_data),
        'total_lab_venues'      : len(lab_venues_data),
        'total_capacity'        : total_capacity,
        'total_seat_slots'      : total_seat_slots,
        'total_student_demand'  : total_student_demand,
        'seat_deficit'          : seat_deficit,
        'num_cohorts'           : n_total,
        'num_feasible'          : n_feasible,
        'num_infeasible'        : n_total - n_feasible,
        'feasibility_pct'       : round(pct, 2),
        'global_feasible'       : global_feasible,
        'total_lecturers'       : len(lecturer_map),
        'warnings_count'        : len(warnings),
        'duplicate_groups'      : len(dup_report),
        'shared_course_codes'   : len(shared_report),
    },
    'warnings'      : warnings[:60],
    'cohorts'       : cohort_results,
    'lecturers'     : lecturer_results[:60],
    'venues'        : venues_data,
    'buildings'     : buildings_list,
    'duplicates'    : dup_report[:50],
    'shared_courses': shared_report[:40],
}

with open(r'$JSON_FILE', 'w') as fh:
    json.dump(report, fh, indent=2)

print(f'  ✔ JSON saved: $JSON_FILE')
print(f'  ▸ Raw allocations       : {total_raw_allocs}')
print(f'  ▸ After dedup           : {total_schedulable} courses to schedule')
print(f'  ▸ Duplicates removed    : {total_dups}')
print(f'  ▸ Cohorts analysed      : {n_total}')
print(f'  ▸ Feasible cohorts      : {n_feasible}/{n_total}  ({round(pct,1)}%)')
print(f'  ▸ Venues                : {len(venues_data)} (capacity {total_capacity:,})')
print(f'  ▸ Shared course codes   : {len(shared_report)}')
PYEOF

if [[ ! -f "$JSON_FILE" ]]; then
  err "Data extraction failed – $JSON_FILE was not created."
  exit 1
fi
success "Data extraction complete"
echo

# ── Step 2: Generate HTML report ──────────────────────────────────────────────
echo -e "${BOLD}[2/3] Generating HTML report …${RESET}"

"$PYTHON" - <<PYEOF2
import json, sys, html as html_mod, re
from datetime import datetime
from collections import defaultdict

JSON_PATH = r'$JSON_FILE'
HTML_PATH = r'$HTML_FILE'

with open(JSON_PATH) as f:
    data = json.load(f)

s   = data['summary']
cfg = data['config']
meta= data['meta']

def pct_bar(pct, width=200):
    colour = '#22c55e' if pct >= 80 else '#f59e0b' if pct >= 50 else '#ef4444'
    return (f'<div style="background:#1e293b;border-radius:4px;height:10px;width:{width}px;overflow:hidden">'
            f'<div style="background:{colour};height:100%;width:{min(100,pct):.1f}%"></div></div>')

def badge(ok, label_ok='Feasible', label_no='Infeasible'):
    if ok:
        return f'<span class="badge badge-ok">{html_mod.escape(label_ok)}</span>'
    return f'<span class="badge badge-fail">{html_mod.escape(label_no)}</span>'

def sev_badge(sev):
    colours = {'HIGH':'#ef4444','MEDIUM':'#f59e0b','LOW':'#64748b'}
    c = colours.get(sev, '#64748b')
    return f'<span style="background:{c};color:#fff;padding:1px 6px;border-radius:3px;font-size:10px;font-weight:600">{sev}</span>'

def esc(s): return html_mod.escape(str(s))

# ── Group cohorts by faculty → department → program ──────────────────────────
by_faculty = defaultdict(lambda: defaultdict(list))
for c in data['cohorts']:
    fac  = c.get('faculty')     or 'Unknown Faculty'
    dept = c.get('department')  or 'Unknown Department'
    by_faculty[fac][dept].append(c)

# ── Build cohort rows ─────────────────────────────────────────────────────────
cohort_rows = []
row_idx = 0
for fac in sorted(by_faculty):
    depts = by_faculty[fac]
    fac_total = sum(len(v) for v in depts.values())
    first_fac = True
    for dept in sorted(depts):
        cohorts = sorted(depts[dept], key=lambda x: (x['program'], x['year'], x['semester']))
        first_dept = True
        for c in cohorts:
            row_idx += 1
            fac_cell  = (f'<td rowspan="{fac_total}" style="background:#0d1b2e;color:#7dd3fc;'
                          'font-size:11px;vertical-align:top;padding-top:10px;font-weight:600;'
                          f'min-width:100px">{esc(fac)}</td>') if first_fac else ''
            dept_cell = (f'<td rowspan="{len(cohorts)}" style="background:#111827;color:#cbd5e1;'
                          'font-size:11px;vertical-align:top;padding-top:10px;'
                          f'min-width:120px">{esc(dept)}</td>') if first_dept else ''
            first_fac  = False
            first_dept = False

            score_col = '#22c55e' if c['score'] >= 80 else '#f59e0b' if c['score'] >= 50 else '#ef4444'

            issues_html = ''
            for iss in c.get('issues', []):
                issues_html += (f'<div style="margin-top:2px">{sev_badge(iss["severity"])} '
                                f'<span style="color:#94a3b8;font-size:10px">{esc(iss["message"])}</span></div>')

            # Breakdown tooltip
            raw   = c['total_courses_raw']
            dups  = c['duplicates_removed']
            sgs   = c['elective_groups_collapsed']
            eve   = c['evening_courses']
            sched = c['courses_to_schedule']
            breakdown = (f'{raw} raw')
            if dups:
                breakdown += f' − {dups} dup'
            if sgs:
                breakdown += f' − {sgs} elec.grp'
            if eve:
                breakdown += f' ({eve} eve.)'

            cohort_rows.append(f'''
              <tr data-fac="{esc(fac)}" data-dept="{esc(dept)}" data-prog="{esc(c["program"])}"
                  data-feasible="{str(c["feasible"]).lower()}">
                {fac_cell}
                {dept_cell}
                <td style="min-width:180px">{esc(c["program"])}</td>
                <td style="text-align:center">Y{c["year"]}S{c["semester"]}</td>
                <td style="text-align:center">{c["num_students"]:,}</td>
                <td style="text-align:center">
                  <span style="font-weight:700;color:#60a5fa">{sched}</span>
                  <div style="font-size:10px;color:#64748b">{esc(breakdown)}</div>
                </td>
                <td style="text-align:center">{sched}/{cfg["total_slots"]}</td>
                <td style="text-align:center">{c["suitable_venues"]}</td>
                <td style="text-align:center">{badge(c["feasible"])}</td>
                <td>
                  <div style="display:flex;align-items:center;gap:6px">
                    {pct_bar(c["score"], 80)}
                    <span style="color:{score_col};font-weight:600;font-size:12px">{c["score"]}%</span>
                  </div>
                  {issues_html}
                </td>
              </tr>''')

cohort_table = '\n'.join(cohort_rows)

# ── Duplicate codes table ─────────────────────────────────────────────────────
dup_rows = ''
if data['duplicates']:
    for d in data['duplicates'][:40]:
        variants = ', '.join(esc(v) for v in d['variants'])
        dup_rows += f'<tr><td><code>{esc(d["norm"])}</code></td><td>{variants}</td><td style="text-align:center">{d["count"]}</td></tr>\n'
else:
    dup_rows = '<tr><td colspan="3" style="text-align:center;color:#22c55e">✔ No duplicate course codes detected</td></tr>'

# ── Shared courses table ──────────────────────────────────────────────────────
shared_rows = ''
if data.get('shared_courses'):
    for sc in data['shared_courses'][:30]:
        progs = '<br>'.join(esc(p) for p in sc['programs'][:4])
        shared_rows += f'<tr><td><code>{esc(sc["norm"])}</code></td><td>{progs}</td><td style="text-align:center">{sc["count"]}</td></tr>\n'
else:
    shared_rows = '<tr><td colspan="3" style="text-align:center;color:#94a3b8">No cross-program shared courses found</td></tr>'

# ── Lecturer table ────────────────────────────────────────────────────────────
lec_rows = ''
for lec in data['lecturers'][:60]:
    lec_rows += f'''<tr>
        <td>{esc(lec["name"])}</td>
        <td style="text-align:center">{lec["courses_unique"]}</td>
        <td style="text-align:center">{lec["courses_raw"]}</td>
        <td style="text-align:center">{lec["cohorts"]}</td>
        <td style="text-align:center">{badge(lec["feasible"])}</td>
      </tr>'''

# ── Venue table ───────────────────────────────────────────────────────────────
venue_rows = ''
for v in sorted(data['venues'], key=lambda x: -x['capacity'])[:80]:
    type_label = '🔬 Workshop' if v.get('is_lab') else ('⭐ Specialized' if v.get('is_specialized') else '🏛 Hall/Room')
    venue_rows += f'''<tr>
        <td><code>{esc(v["code"])}</code></td>
        <td>{esc(v["name"])}</td>
        <td>{esc(v["building"])}</td>
        <td style="text-align:center">{v["capacity"]:,}</td>
        <td style="text-align:center">{type_label}</td>
      </tr>'''
if not venue_rows:
    venue_rows = '<tr><td colspan="5" style="text-align:center;color:#f59e0b">⚠ No venue data found – add venues via the admin panel</td></tr>'

# ── Building table ────────────────────────────────────────────────────────────
building_rows = ''
for b in data['buildings'][:30]:
    building_rows += f'''<tr>
        <td>{esc(b["name"])}</td>
        <td style="text-align:center">{b["venues"]}</td>
        <td style="text-align:center">{b["capacity"]:,}</td>
      </tr>'''

# ── Warnings ──────────────────────────────────────────────────────────────────
warn_items = ''
for w in data['warnings']:
    warn_items += f'<li style="margin-bottom:3px;color:#fbbf24">{esc(w)}</li>'
if not warn_items:
    warn_items = '<li style="color:#22c55e">No scheduling warnings — all constraints satisfied!</li>'

overall_col  = '#22c55e' if s['global_feasible'] else '#ef4444'
overall_text = 'FEASIBLE' if s['global_feasible'] else 'INFEASIBLE'
overall_icon = '✅' if s['global_feasible'] else '❌'

generated_at = datetime.fromisoformat(meta['generated_at']).strftime('%d %b %Y %H:%M:%S')

demand_ok = s['seat_deficit'] == 0

HTML = f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Timetable Feasibility Report v2.0</title>
<style>
  :root {{
    --bg:#0a0f1e; --surface:#111827; --surface2:#1e293b;
    --border:#1e2d3d; --text:#e2e8f0; --muted:#64748b;
    --accent:#3b82f6; --ok:#22c55e; --warn:#f59e0b; --fail:#ef4444;
    --font:'Segoe UI',system-ui,-apple-system,sans-serif;
  }}
  *{{box-sizing:border-box;margin:0;padding:0}}
  body{{background:var(--bg);color:var(--text);font-family:var(--font);font-size:14px}}
  header{{background:linear-gradient(135deg,#0f1f3d 0%,#1a1040 100%);
          border-bottom:1px solid var(--border);padding:18px 32px}}
  header h1{{font-size:20px;font-weight:700;color:#93c5fd}}
  header p{{color:var(--muted);font-size:11px;margin-top:4px}}
  .container{{max-width:1500px;margin:0 auto;padding:20px 32px}}
  .grid-5{{display:grid;grid-template-columns:repeat(5,1fr);gap:12px;margin-bottom:20px}}
  .grid-4{{display:grid;grid-template-columns:repeat(4,1fr);gap:12px;margin-bottom:20px}}
  .grid-3{{display:grid;grid-template-columns:repeat(3,1fr);gap:12px;margin-bottom:20px}}
  .card{{background:var(--surface);border:1px solid var(--border);border-radius:10px;padding:16px}}
  .card-title{{font-size:10px;text-transform:uppercase;letter-spacing:1px;color:var(--muted);margin-bottom:6px}}
  .card-val{{font-size:26px;font-weight:700}}
  .card-sub{{font-size:11px;color:var(--muted);margin-top:3px}}
  .status-banner{{border-radius:12px;padding:18px 24px;display:flex;align-items:center;
                  gap:16px;margin-bottom:24px;border:2px solid}}
  .section{{margin-bottom:32px}}
  .section-title{{font-size:15px;font-weight:600;color:#93c5fd;
                  border-bottom:1px solid var(--border);padding-bottom:8px;margin-bottom:14px}}
  .table-wrap{{overflow-x:auto;border-radius:8px;border:1px solid var(--border)}}
  table{{width:100%;border-collapse:collapse;font-size:12px}}
  thead th{{background:var(--surface2);color:var(--muted);text-transform:uppercase;
            font-size:10px;letter-spacing:.5px;padding:9px 10px;text-align:left;
            position:sticky;top:0;z-index:1}}
  tbody tr{{border-bottom:1px solid var(--border)}}
  tbody tr:hover{{background:rgba(59,130,246,.07)}}
  tbody td{{padding:7px 10px;vertical-align:middle}}
  .badge{{padding:2px 9px;border-radius:12px;font-size:10px;font-weight:600}}
  .badge-ok{{background:rgba(34,197,94,.15);color:#86efac}}
  .badge-fail{{background:rgba(239,68,68,.15);color:#fca5a5}}
  .warn-list{{background:rgba(245,158,11,.07);border:1px solid rgba(245,158,11,.3);
              border-radius:8px;padding:14px 18px}}
  .warn-list ul{{padding-left:18px}}
  nav.tabs{{display:flex;gap:2px;border-bottom:1px solid var(--border)}}
  nav.tabs button{{background:transparent;border:none;color:var(--muted);padding:9px 16px;
                   cursor:pointer;font-size:12px;border-bottom:2px solid transparent;transition:all .2s}}
  nav.tabs button.active{{color:#93c5fd;border-bottom-color:#3b82f6}}
  nav.tabs button:hover{{color:var(--text)}}
  .tab-pane{{display:none;padding-top:16px}}
  .tab-pane.active{{display:block}}
  .cfg-grid{{display:grid;grid-template-columns:repeat(7,1fr);gap:10px;margin-bottom:20px}}
  .cfg-item{{background:var(--surface2);border-radius:8px;padding:10px;text-align:center}}
  .cfg-item .label{{font-size:9px;text-transform:uppercase;color:var(--muted);margin-bottom:3px}}
  .cfg-item .val{{font-size:18px;font-weight:700;color:#93c5fd}}
  .filter-bar{{display:flex;gap:8px;align-items:center;margin-bottom:12px;flex-wrap:wrap}}
  input#search{{background:var(--surface2);border:1px solid var(--border);color:var(--text);
                padding:6px 12px;border-radius:6px;font-size:12px;width:240px}}
  input#search::placeholder{{color:var(--muted)}}
  select.filter-sel{{background:var(--surface2);border:1px solid var(--border);color:var(--text);
                     padding:6px 8px;border-radius:6px;font-size:11px}}
  .tag{{display:inline-block;padding:1px 6px;border-radius:4px;font-size:10px;margin-right:2px}}
  .tag-dup{{background:rgba(239,68,68,.15);color:#fca5a5}}
  .tag-elec{{background:rgba(168,85,247,.15);color:#d8b4fe}}
  .tag-eve{{background:rgba(251,191,36,.15);color:#fde68a}}
  code{{background:var(--surface2);padding:1px 5px;border-radius:3px;font-size:11px}}
  .footer{{text-align:center;color:var(--muted);font-size:10px;padding:20px;
           border-top:1px solid var(--border);margin-top:32px}}
  @media(max-width:900px){{
    .grid-5,.grid-4,.cfg-grid{{grid-template-columns:repeat(2,1fr)}}
  }}
</style>
</head>
<body>
<header>
  <h1>🎓 University Timetable Feasibility Report <span style="font-size:13px;opacity:.6">v2.0</span></h1>
  <p>Generated: {generated_at} &nbsp;·&nbsp; Semester filter: {meta["semester_filter"]}
     &nbsp;·&nbsp; {s["total_allocations_raw"]:,} allocations → <strong style="color:#93c5fd">{s["total_schedulable"]:,} to schedule</strong>
     &nbsp;·&nbsp; {s["total_duplicates_found"]} duplicates removed</p>
</header>
<div class="container">

<!-- Status Banner -->
<div class="status-banner" style="border-color:{overall_col};background:rgba({'34,197,94' if s['global_feasible'] else '239,68,68'},.08)">
  <span style="font-size:38px">{overall_icon}</span>
  <div>
    <div style="font-size:22px;font-weight:800;color:{overall_col}">{overall_text}</div>
    <div style="color:var(--muted);margin-top:3px;font-size:13px">
      {s["num_feasible"]}/{s["num_cohorts"]} program cohorts can be scheduled
      ({s["feasibility_pct"]:.1f}% feasibility) &nbsp;·&nbsp;
      Scheduler has <strong style="color:#93c5fd">{s["total_schedulable"]:,}</strong> unique courses to place
      (from {s["total_allocations_raw"]:,} raw allocations)
    </div>
  </div>
  <div style="margin-left:auto;text-align:right">
    {pct_bar(s["feasibility_pct"], 160)}
    <div style="color:var(--muted);font-size:10px;margin-top:3px">University Feasibility</div>
  </div>
</div>

<!-- Scheduler Config -->
<div class="cfg-grid">
  <div class="cfg-item"><div class="label">Window</div><div class="val" style="font-size:12px">{cfg["start_time"]}–{cfg["end_time"]}</div></div>
  <div class="cfg-item"><div class="label">Slot Size</div><div class="val">{cfg["slot_size_hrs"]}h</div></div>
  <div class="cfg-item"><div class="label">Slots/Day</div><div class="val">{cfg["slots_per_day"]}</div></div>
  <div class="cfg-item"><div class="label">Days/Week</div><div class="val">{cfg["days_per_week"]}</div></div>
  <div class="cfg-item"><div class="label">Total Slots</div><div class="val">{cfg["total_slots"]}</div></div>
  <div class="cfg-item"><div class="label">Venues</div><div class="val">{s["total_venues"]}</div></div>
  <div class="cfg-item"><div class="label">Total Cap</div><div class="val" style="font-size:14px">{s["total_capacity"]:,}</div></div>
</div>

<!-- KPI Cards -->
<div class="grid-5">
  <div class="card">
    <div class="card-title">Raw Allocations</div>
    <div class="card-val" style="color:#a78bfa">{s["total_allocations_raw"]:,}</div>
    <div class="card-sub">Submitted to timetabling</div>
  </div>
  <div class="card">
    <div class="card-title">To Schedule</div>
    <div class="card-val" style="color:#60a5fa">{s["total_schedulable"]:,}</div>
    <div class="card-sub">After dedup + elective collapse</div>
  </div>
  <div class="card">
    <div class="card-title">Duplicates Removed</div>
    <div class="card-val" style="color:{"#f59e0b" if s["total_duplicates_found"] else "#22c55e"}">{s["total_duplicates_found"]}</div>
    <div class="card-sub">{s["duplicate_groups"]} unique code groups</div>
  </div>
  <div class="card">
    <div class="card-title">Seat Deficit</div>
    <div class="card-val" style="color:{"#ef4444" if s["seat_deficit"] > 0 else "#22c55e"}">{s["seat_deficit"]:,}</div>
    <div class="card-sub">{"⚠ Capacity shortfall" if s["seat_deficit"] > 0 else "✔ Capacity OK" if s["total_venues"] > 0 else "No venue data yet"}</div>
  </div>
  <div class="card">
    <div class="card-title">Lecturers</div>
    <div class="card-val" style="color:#f472b6">{s["total_lecturers"]}</div>
    <div class="card-sub">Assigned across cohorts</div>
  </div>
</div>
<div class="grid-3">
  <div class="card">
    <div class="card-title">Feasible Cohorts</div>
    <div class="card-val" style="color:#22c55e">{s["num_feasible"]}</div>
    <div class="card-sub">Out of {s["num_cohorts"]} analysed</div>
  </div>
  <div class="card">
    <div class="card-title">Infeasible Cohorts</div>
    <div class="card-val" style="color:#ef4444">{s["num_infeasible"]}</div>
    <div class="card-sub">Require intervention</div>
  </div>
  <div class="card">
    <div class="card-title">Shared Course Codes</div>
    <div class="card-val" style="color:#fb923c">{s["shared_course_codes"]}</div>
    <div class="card-sub">Same code in ≥2 programs</div>
  </div>
</div>

<!-- Warnings -->
{'<div class="section"><div class="section-title">⚠ Scheduling Warnings</div><div class="warn-list"><ul>' + warn_items + '</ul></div></div>' if data['warnings'] else ''}

<!-- Tabbed Sections -->
<div class="section">
  <nav class="tabs" id="mainTabs">
    <button class="active" onclick="showTab('cohorts',this)">📅 Program Cohorts ({len(data['cohorts'])})</button>
    <button onclick="showTab('duplicates',this)">🔁 Duplicates ({len(data['duplicates'])})</button>
    <button onclick="showTab('shared',this)">🔗 Shared Courses</button>
    <button onclick="showTab('lecturers',this)">👨‍🏫 Lecturers ({len(data['lecturers'])})</button>
    <button onclick="showTab('venues',this)">🏛 Venues ({len(data['venues'])})</button>
    <button onclick="showTab('buildings',this)">🏢 Buildings</button>
  </nav>

  <!-- Cohorts Tab -->
  <div class="tab-pane active" id="tab-cohorts">
    <div class="filter-bar">
      <input type="text" id="search" placeholder="Search program, dept, faculty…" oninput="filterCohorts()">
      <select class="filter-sel" id="filterFeasible" onchange="filterCohorts()">
        <option value="">All statuses</option>
        <option value="feasible">Feasible only</option>
        <option value="infeasible">Infeasible only</option>
      </select>
      <select class="filter-sel" id="filterYear" onchange="filterCohorts()">
        <option value="">All years</option>
        <option value="Y1">Year 1</option>
        <option value="Y2">Year 2</option>
        <option value="Y3">Year 3</option>
        <option value="Y4">Year 4</option>
        <option value="Y5">Year 5</option>
        <option value="Y6">Year 6</option>
      </select>
      <select class="filter-sel" id="filterSem" onchange="filterCohorts()">
        <option value="">All semesters</option>
        <option value="S1">Sem 1</option>
        <option value="S2">Sem 2</option>
      </select>
      <span id="rowCount" style="color:var(--muted);font-size:11px"></span>
    </div>
    <div class="table-wrap">
      <table id="cohortTable">
        <thead>
          <tr>
            <th>Faculty</th><th>Department</th><th>Program</th><th>Yr/Sem</th>
            <th>Students</th>
            <th title="Courses to schedule after dedup + elective collapse">Courses<br>to Schedule</th>
            <th title="Slots needed vs available">Slots<br>Needed/Avail</th>
            <th>Suitable<br>Venues</th><th>Status</th><th>Score &amp; Issues</th>
          </tr>
        </thead>
        <tbody id="cohortBody">
          {cohort_table}
        </tbody>
      </table>
    </div>
    <div style="margin-top:8px;font-size:11px;color:var(--muted)">
      <span class="tag tag-dup">dup</span> = duplicate removed &nbsp;
      <span class="tag tag-elec">elec.grp</span> = elective group collapsed to 1 slot &nbsp;
      <span class="tag tag-eve">eve.</span> = evening/weekend (separate schedule)
    </div>
  </div>

  <!-- Duplicates Tab -->
  <div class="tab-pane" id="tab-duplicates">
    <p style="color:var(--muted);font-size:12px;margin-bottom:12px">
      Courses with the same normalised code within the same program/year/semester cohort.
      The analyser keeps the first occurrence and removes the rest from the schedulable count.
    </p>
    <div class="table-wrap">
      <table>
        <thead><tr><th>Normalised Code</th><th>Variant Codes Found</th><th style="text-align:center">Count</th></tr></thead>
        <tbody>{dup_rows}</tbody>
      </table>
    </div>
  </div>

  <!-- Shared Courses Tab -->
  <div class="tab-pane" id="tab-shared">
    <p style="color:var(--muted);font-size:12px;margin-bottom:12px">
      Course codes that appear in ≥2 different programs. These create cross-program lecturer
      conflicts and must be scheduled in a slot where none of those programs have other classes.
    </p>
    <div class="table-wrap">
      <table>
        <thead><tr><th>Normalised Code</th><th>Programs Sharing It</th><th style="text-align:center">Prog Count</th></tr></thead>
        <tbody>{shared_rows}</tbody>
      </table>
    </div>
  </div>

  <!-- Lecturers Tab -->
  <div class="tab-pane" id="tab-lecturers">
    <div class="table-wrap">
      <table>
        <thead>
          <tr>
            <th>Lecturer</th>
            <th style="text-align:center" title="Unique normalised course codes">Unique Courses</th>
            <th style="text-align:center" title="Raw allocation count">Raw Allocs</th>
            <th style="text-align:center">Cohorts</th>
            <th style="text-align:center">Status</th>
          </tr>
        </thead>
        <tbody>{lec_rows}</tbody>
      </table>
    </div>
  </div>

  <!-- Venues Tab -->
  <div class="tab-pane" id="tab-venues">
    <div class="table-wrap">
      <table>
        <thead><tr><th>Code</th><th>Name</th><th>Building</th><th>Capacity</th><th>Type</th></tr></thead>
        <tbody>{venue_rows}</tbody>
      </table>
    </div>
  </div>

  <!-- Buildings Tab -->
  <div class="tab-pane" id="tab-buildings">
    <div class="table-wrap">
      <table>
        <thead><tr><th>Building</th><th style="text-align:center">Venues</th><th style="text-align:center">Total Capacity</th></tr></thead>
        <tbody>{building_rows}</tbody>
      </table>
    </div>
  </div>
</div><!-- /section -->

<div class="footer">
  University Timetable Feasibility Analyzer v2.0 &nbsp;·&nbsp;
  Report: <code>{HTML_PATH}</code>
</div>
</div><!-- /container -->

<script>
function showTab(id, btn) {{
  document.querySelectorAll('.tab-pane').forEach(p => p.classList.remove('active'));
  document.querySelectorAll('nav.tabs button').forEach(b => b.classList.remove('active'));
  document.getElementById('tab-' + id).classList.add('active');
  btn.classList.add('active');
}}

function filterCohorts() {{
  const q    = document.getElementById('search').value.toLowerCase();
  const feas = document.getElementById('filterFeasible').value;
  const yr   = document.getElementById('filterYear').value;
  const sem  = document.getElementById('filterSem').value;
  const rows = document.querySelectorAll('#cohortBody tr');
  let vis = 0;
  rows.forEach(row => {{
    const text    = row.textContent.toLowerCase();
    const isFeas  = row.dataset.feasible === 'true';
    const yrSem   = row.querySelector('td:nth-child(4)') ? row.querySelector('td:nth-child(4)').textContent.trim() : '';
    const matchQ  = !q    || text.includes(q);
    const matchF  = !feas || (feas === 'feasible' ? isFeas : !isFeas);
    const matchY  = !yr   || yrSem.startsWith(yr);
    const matchS  = !sem  || yrSem.includes(sem);
    const show = matchQ && matchF && matchY && matchS;
    row.style.display = show ? '' : 'none';
    if (show) vis++;
  }});
  document.getElementById('rowCount').textContent = vis + ' cohort(s) shown';
}}

window.addEventListener('DOMContentLoaded', () => {{
  const total = document.querySelectorAll('#cohortBody tr').length;
  document.getElementById('rowCount').textContent = total + ' cohort(s) shown';
}});
</script>
</body>
</html>"""

with open(HTML_PATH, 'w', encoding='utf-8') as fh:
    fh.write(HTML)

print(f'  ✔ HTML saved: {HTML_PATH}')
PYEOF2

if [[ ! -f "$HTML_FILE" ]]; then
  err "HTML generation failed."
  exit 1
fi
success "HTML report generated"
echo

# ── Step 3: Open in browser ───────────────────────────────────────────────────
echo -e "${BOLD}[3/3] Opening report …${RESET}"

open_in_browser() {
  local url="$1"
  local browsers=(
    google-chrome google-chrome-stable chromium chromium-browser
    firefox firefox-esr brave-browser brave microsoft-edge msedge
    epiphany-browser epiphany opera
  )
  for b in "${browsers[@]}"; do
    if command -v "$b" &>/dev/null; then
      "$b" "$url" &>/dev/null 2>&1 &
      disown
      success "Opened with: $b"
      return 0
    fi
  done
  if command -v open &>/dev/null && [[ "$(uname)" == "Darwin" ]]; then
    open "$url"; success "Opened via macOS open"; return 0
  fi
  if command -v cmd.exe &>/dev/null; then
    cmd.exe /c start "$url" &>/dev/null 2>&1 &
    success "Opened via Windows cmd.exe"; return 0
  fi
  if command -v powershell.exe &>/dev/null; then
    powershell.exe -Command "Start-Process '$url'" &>/dev/null 2>&1 &
    success "Opened via PowerShell"; return 0
  fi
  if command -v xdg-mime &>/dev/null; then
    local da; da="$(xdg-mime query default text/html 2>/dev/null || true)"
    if echo "$da" | grep -qiE '(chrome|chromium|firefox|brave|opera|edge|epiphany|vivaldi|waterfox)'; then
      xdg-open "$url" &>/dev/null 2>&1 &
      disown
      success "Opened via xdg-open ($da)"; return 0
    else
      warn "xdg default '$da' not a browser — skipping"
    fi
  fi
  if "$PYTHON" -c "import webbrowser; webbrowser.open('$url')" &>/dev/null 2>&1; then
    success "Opened via Python webbrowser"; return 0
  fi
  return 1
}

if $OPEN_BROWSER; then
  ABS_HTML="$(realpath "$HTML_FILE")"
  FILE_URL="file://${ABS_HTML}"
  if ! open_in_browser "$FILE_URL"; then
    warn "Could not detect a browser. Open this URL manually:"
    echo
    echo -e "    ${YELLOW}${FILE_URL}${RESET}"
    echo
    if "$PYTHON" -c "import http.server" &>/dev/null 2>&1; then
      PORT=$("$PYTHON" -c "import socket; s=socket.socket(); s.bind(('',0)); print(s.getsockname()[1]); s.close()")
      info "Starting local HTTP server on port $PORT …"
      (cd "$(dirname "$ABS_HTML")" && "$PYTHON" -m http.server "$PORT" &>/dev/null 2>&1) &
      disown
      LOCAL_URL="http://localhost:${PORT}/$(basename "$ABS_HTML")"
      echo -e "    ${GREEN}${LOCAL_URL}${RESET}"
      echo
      open_in_browser "$LOCAL_URL" || true
    fi
  fi
else
  ABS_HTML="$(realpath "$HTML_FILE")"
  info "Browser not opened (--no-browser)"
  echo -e "    ${YELLOW}file://${ABS_HTML}${RESET}"
  echo
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo
box "Analysis Complete"
echo
"$PYTHON" -c "
import json
d = json.load(open(r'$JSON_FILE'))
s = d['summary']
c = d['config']
ok  = '\033[0;32m✔\033[0m'
bad = '\033[0;31m✖\033[0m'
sep = '─' * 64

print(f'  Scheduler window  : {c[\"start_time\"]} – {c[\"end_time\"]}  ({c[\"total_slots\"]} slots total)')
print(f'  Venues            : {s[\"total_venues\"]}  (capacity {s[\"total_capacity\"]:,}  seat-slots {s[\"total_seat_slots\"]:,})')
print(sep)
print(f'  Raw allocations   : {s[\"total_allocations_raw\"]:,}')
print(f'  Duplicates removed: {s[\"total_duplicates_found\"]}  ({s[\"duplicate_groups\"]} groups)')
print(f'  TO SCHEDULE       : {s[\"total_schedulable\"]:,}  courses  ← what the scheduler will see')
print(f'  Shared codes      : {s[\"shared_course_codes\"]}  (same code in ≥2 programs)')
print(sep)
print(f'  Lecturers         : {s[\"total_lecturers\"]}')
print(f'  Student demand    : {s[\"total_student_demand\"]:,}  seat-needs')
print(f'  Seat deficit      : {s[\"seat_deficit\"]:,}  ({ok if s[\"seat_deficit\"]==0 else bad})')
print(sep)
print(f'  Feasible cohorts  : {s[\"num_feasible\"]}/{s[\"num_cohorts\"]}  ({s[\"feasibility_pct\"]}%)')
status = 'FEASIBLE' if s['global_feasible'] else 'INFEASIBLE'
col    = '\033[0;32m' if s['global_feasible'] else '\033[0;31m'
print(f'  Overall status    : {col}{status}\033[0m')
if d['warnings']:
    print()
    print(f'  Warnings ({len(d[\"warnings\"])}) — first 8:')
    for w in d['warnings'][:8]:
        print(f'    \033[1;33m⚠\033[0m  {w}')
    if len(d['warnings']) > 8:
        print(f'       … and {len(d[\"warnings\"])-8} more (see HTML)')
"
echo
success "Reports saved to: $OUTPUT_DIR"
echo