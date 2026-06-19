#!/usr/bin/env bash
# =============================================================================
#  University Timetabling System — All-in-One Report Generator
#  Usage: chmod +x report.sh && ./report.sh [--no-open] [--data-only] [--html-only]
#
#  This script is self-contained — no other files are needed.
#  It will:
#    1. Extract data from MySQL (or SQLite fallback) → report_data.json
#    2. Generate timetable_report.html (interactive visual report)
#    3. Open the HTML in your default browser
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# ── Colours ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

echo ""
echo -e "${BOLD}${BLUE}╔══════════════════════════════════════════════════════════════╗${RESET}"
echo -e "${BOLD}${BLUE}║  🎓  University Timetabling System — Report Generator         ║${RESET}"
echo -e "${BOLD}${BLUE}╚══════════════════════════════════════════════════════════════╝${RESET}"
echo ""
echo -e "${CYAN}  ⏱️  Started at: $(date '+%Y-%m-%d %H:%M:%S')${RESET}"
echo ""

# ── Argument parsing ──────────────────────────────────────────────────────────
NO_OPEN=false; DATA_ONLY=false; HTML_ONLY=false
for arg in "$@"; do
  case "$arg" in
    --no-open)   NO_OPEN=true ;;
    --data-only) DATA_ONLY=true ;;
    --html-only) HTML_ONLY=true ;;
    --help|-h)
      echo "Usage: ./report.sh [--no-open] [--data-only] [--html-only]"
      echo "  --no-open    Generate report but don't open browser"
      echo "  --data-only  Only extract data (skip HTML generation)"
      echo "  --html-only  Only regenerate HTML from existing report_data.json"
      exit 0 ;;
  esac
done

# ── Find Python ───────────────────────────────────────────────────────────────
PYTHON=""
for py in python3 python; do
  if command -v "$py" &>/dev/null; then PYTHON="$py"; break; fi
done
if [[ -z "$PYTHON" ]]; then
  echo -e "${RED}  ❌  Python not found. Please install Python 3.8+${RESET}"; exit 1
fi
echo -e "${GREEN}  ✅  Python: $($PYTHON --version 2>&1)${RESET}"

# ── Install dependencies ──────────────────────────────────────────────────────
echo -e "${CYAN}  📦  Checking dependencies …${RESET}"
$PYTHON -c "import pymysql" 2>/dev/null || {
  echo -e "${YELLOW}     Installing PyMySQL …${RESET}"
  $PYTHON -m pip install PyMySQL --break-system-packages -q 2>/dev/null || \
  $PYTHON -m pip install PyMySQL -q 2>/dev/null || true
}
echo -e "${GREEN}  ✅  Dependencies OK${RESET}"

# =============================================================================
#  STEP 1 — DATA EXTRACTION  (embedded Python)
# =============================================================================
if [[ "$HTML_ONLY" == false ]]; then
  echo ""
  echo -e "${BOLD}  ━━━ Step 1 of 2: Data Extraction ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
  echo ""

  $PYTHON - "$SCRIPT_DIR" <<'EXTRACT_PY'
#!/usr/bin/env python3
"""Embedded data extractor — writes report_data.json"""

import sys, os, json, re, sqlite3
from collections import defaultdict
from datetime import datetime

BASE_DIR = sys.argv[1]

def load_env():
    env = {}
    for path in [os.path.join(BASE_DIR, '.env'), os.path.join(BASE_DIR, '../.env')]:
        if os.path.exists(path):
            with open(path) as f:
                for line in f:
                    line = line.strip()
                    if line and '=' in line and not line.startswith('#'):
                        k, v = line.split('=', 1)
                        env[k.strip()] = v.strip()
            break
    return env

def get_connection():
    env = load_env()
    engine = env.get('DB_ENGINE', 'django.db.backends.sqlite3')
    if 'mysql' in engine:
        try:
            import pymysql
            conn = pymysql.connect(
                host=env.get('DB_HOST', 'localhost'),
                user=env.get('DB_USER', 'root'),
                password=env.get('DB_PASSWORD', ''),
                database=env.get('DB_NAME', 'timetabling_db'),
                port=int(env.get('DB_PORT', '3306')),
                cursorclass=pymysql.cursors.DictCursor,
                connect_timeout=5,
            )
            print("✅  Connected to MySQL")
            return conn, 'mysql'
        except Exception as e:
            print(f"⚠️   MySQL unavailable ({e}), falling back to SQLite …")
    for candidate in [
        os.path.join(BASE_DIR, 'db.sqlite3'),
        os.path.join(BASE_DIR, '../db.sqlite3'),
    ]:
        if os.path.exists(candidate):
            conn = sqlite3.connect(candidate)
            conn.row_factory = sqlite3.Row
            print(f"✅  Connected to SQLite: {candidate}")
            return conn, 'sqlite'
    sys.exit("❌  No database found. Check your .env or db.sqlite3 path.")

def qfetch(conn, sql, params=()):
    cur = conn.cursor()
    cur.execute(sql, params)
    rows = cur.fetchall()
    if rows and not isinstance(rows[0], dict):
        rows = [dict(r) for r in rows]
    return rows

def analyse_programs(conn):
    return qfetch(conn, """
        SELECT p.id, p.name as program_name, d.name as dept_name,
               COUNT(pc.id) as course_count
        FROM program_management_program p
        LEFT JOIN department_management_department d ON p.department_id=d.id
        LEFT JOIN program_management_programcourse pc ON pc.program_id=p.id
        GROUP BY p.id, p.name, d.name ORDER BY d.name, p.name
    """)

def analyse_allocations_per_program_year(conn):
    rows = qfetch(conn, """
        SELECT ca.id, ca.course_code, ca.course_name, ca.number_of_students,
               ca.is_elective, ca.intake, ca.approved_by_dvc, ca.rejected_by_dvc,
               ca.submitted_to_tt, ca.is_evening_weekend,
               p.id as program_id, p.name as program_name, d.name as dept_name,
               pc.year, pc.semester
        FROM course_allocation_courseallocation ca
        LEFT JOIN program_management_program p ON ca.program_id=p.id
        LEFT JOIN department_management_department d ON ca.department_id=d.id
        LEFT JOIN program_management_programcourse pc ON ca.program_course_id=pc.id
        ORDER BY p.name, pc.year, pc.semester, ca.course_code
    """)
    by_key = defaultdict(list)
    for r in rows:
        by_key[(r['program_name'] or 'Unknown', r['year'] or 0, r['semester'] or 0)].append(r)
    summary = []
    for (prog, year, sem), courses in sorted(by_key.items()):
        summary.append({
            'program': prog, 'year': year, 'semester': sem,
            'total_courses': len(courses),
            'approved': sum(1 for c in courses if c['approved_by_dvc']),
            'rejected': sum(1 for c in courses if c['rejected_by_dvc']),
            'elective_count': sum(1 for c in courses if c['is_elective']),
            'evening_count': sum(1 for c in courses if c['is_evening_weekend']),
            'courses': courses,
        })
    return summary

def detect_duplicate_course_codes(conn):
    rows = qfetch(conn, """
        SELECT ca.id, ca.course_code, ca.course_name,
               p.id as program_id, p.name as program_name, pc.year, pc.semester
        FROM course_allocation_courseallocation ca
        LEFT JOIN program_management_program p ON ca.program_id=p.id
        LEFT JOIN program_management_programcourse pc ON ca.program_course_id=pc.id
        WHERE ca.program_id IS NOT NULL ORDER BY p.name, pc.year, ca.course_code
    """)
    def normalize(code):
        c = re.sub(r'[\s\-_]+', '', code.upper())
        return re.sub(r'B$', '', c)
    groups = defaultdict(list)
    for r in rows:
        groups[(r['program_id'], normalize(r['course_code']), r['year'])].append(r)
    dups = []
    for (pid, norm, year), members in groups.items():
        if len(members) > 1:
            dups.append({
                'program': members[0]['program_name'], 'year': year,
                'normalized_code': norm,
                'variants': [{'id': m['id'], 'code': m['course_code'],
                               'name': m['course_name'], 'semester': m['semester']}
                             for m in members],
            })
    return sorted(dups, key=lambda x: (x['program'], x['year']))

def analyse_selection_groups(conn):
    groups = qfetch(conn, """
        SELECT sg.id, sg.name, d.name as dept_name, p.name as program_name,
               COUNT(sgc.courseallocation_id) as course_count
        FROM course_allocation_selectiongroup sg
        LEFT JOIN department_management_department d ON sg.department_id=d.id
        LEFT JOIN program_management_program p ON sg.program_id=p.id
        LEFT JOIN course_allocation_selectiongroup_courses sgc ON sgc.selectiongroup_id=sg.id
        GROUP BY sg.id, sg.name, d.name, p.name ORDER BY d.name, sg.name
    """)
    gc = qfetch(conn, """
        SELECT sgc.selectiongroup_id, ca.course_code, ca.course_name,
               ca.number_of_students, ca.is_elective
        FROM course_allocation_selectiongroup_courses sgc
        JOIN course_allocation_courseallocation ca ON ca.id=sgc.courseallocation_id
    """)
    gc_map = defaultdict(list)
    for r in gc: gc_map[r['selectiongroup_id']].append(r)
    for g in groups: g['courses'] = gc_map.get(g['id'], [])
    base_sels = qfetch(conn, """
        SELECT bs.id, pc.course_code, pc.course_name, pc.year, pc.semester,
               d.name as dept_name, p.name as program_name
        FROM course_allocation_baseselection bs
        JOIN program_management_programcourse pc ON bs.program_course_id=pc.id
        JOIN department_management_department d ON bs.department_id=d.id
        JOIN program_management_program p ON pc.program_id=p.id
        ORDER BY d.name, pc.year, pc.course_code
    """)
    return {'groups': groups, 'base_selections': base_sels}

def analyse_timetable_slots(conn):
    config = qfetch(conn, "SELECT * FROM timetable_schedulerconfig LIMIT 1")
    cfg = config[0] if config else {'start_time': '07:00:00', 'end_time': '19:00:00', 'slot_size': 3}
    def parse_time(t):
        # Handle Python timedelta (MySQL TIME columns come back as timedelta)
        import datetime as dt
        if isinstance(t, dt.timedelta):
            total = int(t.total_seconds())
            return total // 60
        s = str(t).strip()
        if not s or s == 'None':
            return None
        # Strip microseconds:  "07:00:00.000000" → "07:00:00"
        s = s.split('.')[0]
        parts = s.split(':')
        try:
            h = int(parts[0]) if len(parts) > 0 and parts[0] != '' else 0
            m = int(parts[1]) if len(parts) > 1 and parts[1] != '' else 0
            return h * 60 + m
        except (ValueError, IndexError):
            return None
    start_min = parse_time(cfg['start_time']) or 7 * 60   # fallback 07:00
    end_min   = parse_time(cfg['end_time'])   or 19 * 60  # fallback 19:00
    slot_min  = int(cfg['slot_size'] or 3) * 60
    slots = []
    t = start_min
    while t + slot_min <= end_min:
        h1, m1 = divmod(t, 60)
        h2, m2 = divmod(t + slot_min, 60)
        slots.append(f"{h1:02d}:{m1:02d}-{h2:02d}:{m2:02d}")
        t += slot_min
    days = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday']
    # Normalise config values so they are JSON-serialisable strings
    cfg_clean = {}
    for k, v in cfg.items():
        import datetime as _dt
        if isinstance(v, _dt.timedelta):
            total = int(v.total_seconds())
            h, m = divmod(total // 60, 60)
            cfg_clean[k] = f"{h:02d}:{m:02d}:00"
        else:
            cfg_clean[k] = v
    return {
        'config': cfg_clean, 'time_slots': slots,
        'slots_per_day': len(slots), 'working_days': days,
        'total_weekly_slots': len(slots) * len(days),
    }

def analyse_scheduled_courses(conn):
    def fetch_entries(table):
        rows = qfetch(conn, f"""
            SELECT tt.day, tt.start_time, tt.end_time,
                   ca.course_code, ca.course_name, ca.number_of_students, ca.intake,
                   v.code as venue_code, v.capacity,
                   p.name as program_name, d.name as dept_name
            FROM {table} tt
            JOIN course_allocation_courseallocation ca ON tt.course_allocation_id=ca.id
            JOIN room_management_venue v ON tt.venue_id=v.id
            LEFT JOIN program_management_program p ON ca.program_id=p.id
            LEFT JOIN department_management_department d ON ca.department_id=d.id
            ORDER BY tt.day, tt.start_time, v.code
        """)
        for r in rows:
            r['start_time'] = parse_time(r['start_time'])
            r['end_time']   = parse_time(r['end_time'])
        return rows
    def parse_time(t):
        import datetime as _dt
        if isinstance(t, _dt.timedelta):
            total = int(t.total_seconds())
            h, m = divmod(total // 60, 60)
            return f"{h:02d}:{m:02d}"
        s = str(t).strip().split('.')[0]
        return s[:5] if s else '00:00'
    temp   = fetch_entries('timetable_temptimetable')
    final  = fetch_entries('timetable_timetable')
    all_e  = temp + final
    over_cap = [e for e in all_e if e['capacity'] and (e['number_of_students'] or 0) > e['capacity']]
    day_order = {'Monday':0,'Tuesday':1,'Wednesday':2,'Thursday':3,'Friday':4,'Saturday':5,'Sunday':6}
    day_counts = defaultdict(int)
    for e in all_e: day_counts[e['day']] += 1
    slot_map = defaultdict(list)
    for e in all_e:
        slot_map[(e['venue_code'], e['day'], str(e['start_time']))].append(e)
    collisions = {k: v for k, v in slot_map.items() if len(v) > 1}
    return {
        'temp_count': len(temp), 'final_count': len(final),
        'total_scheduled': len(all_e), 'entries': all_e,
        'over_capacity': over_cap,
        'day_distribution': dict(sorted(day_counts.items(), key=lambda x: day_order.get(x[0], 9))),
        'venue_collisions': [{'venue': k[0], 'day': k[1], 'time': k[2], 'courses': v}
                             for k, v in collisions.items()],
    }

def identify_impossible_courses(conn, slot_info, alloc_summary):
    venues = qfetch(conn, "SELECT code, capacity FROM room_management_venue WHERE capacity IS NOT NULL")
    max_cap = max((v['capacity'] for v in venues), default=0)
    impossible = []
    for entry in alloc_summary:
        for c in entry['courses']:
            students = c['number_of_students'] or 0
            if students > max_cap:
                impossible.append({
                    'course_code': c['course_code'], 'course_name': c['course_name'],
                    'program': entry['program'], 'year': entry['year'], 'students': students,
                    'reasons': [f"Student count ({students}) exceeds largest venue ({max_cap})"],
                })
    return impossible

def analyse_venues(conn):
    venues = qfetch(conn, """
        SELECT v.id, v.code, v.capacity, v.exam_capacity,
               v.is_specialized, v.is_workshop,
               b.name as building_name, b.code as building_code,
               f.name as faculty_name
        FROM room_management_venue v
        LEFT JOIN room_management_building b ON v.building_id=b.id
        LEFT JOIN faculty_management_faculty f ON b.faculty_id=f.id
        ORDER BY v.capacity DESC
    """)
    buckets = {'< 50': 0, '50–99': 0, '100–199': 0, '200–499': 0, '500+': 0, 'Unknown': 0}
    for v in venues:
        cap = v['capacity']
        if cap is None:         buckets['Unknown'] += 1
        elif cap < 50:          buckets['< 50'] += 1
        elif cap < 100:         buckets['50–99'] += 1
        elif cap < 200:         buckets['100–199'] += 1
        elif cap < 500:         buckets['200–499'] += 1
        else:                   buckets['500+'] += 1
    return {
        'venues': venues, 'total_venues': len(venues),
        'total_capacity': sum(v['capacity'] for v in venues if v['capacity']),
        'capacity_buckets': buckets,
        'specialized_count': sum(1 for v in venues if v['is_specialized']),
        'workshop_count': sum(1 for v in venues if v['is_workshop']),
    }

def department_summary(conn):
    return qfetch(conn, """
        SELECT d.name as dept_name,
               COUNT(DISTINCT p.id) as programs,
               COUNT(DISTINCT ca.id) as allocations,
               COUNT(DISTINCT l.id) as lecturers
        FROM department_management_department d
        LEFT JOIN program_management_program p ON p.department_id=d.id
        LEFT JOIN course_allocation_courseallocation ca ON ca.department_id=d.id
        LEFT JOIN lecturer_portal_lecturer l ON l.department_id=d.id
        GROUP BY d.id, d.name ORDER BY d.name
    """)

def main():
    print("\n🔍  University Timetabling — Data Analysis")
    print("=" * 50)
    conn, db_type = get_connection()
    print("📊  Extracting programs …")
    programs = analyse_programs(conn)
    print("📋  Extracting allocations …")
    alloc_summary = analyse_allocations_per_program_year(conn)
    print("🔍  Detecting duplicate codes …")
    duplicates = detect_duplicate_course_codes(conn)
    print("🗂️   Analysing selection groups …")
    selection_data = analyse_selection_groups(conn)
    print("⏰  Analysing timetable slots …")
    slot_info = analyse_timetable_slots(conn)
    print("📅  Analysing scheduled entries …")
    sched = analyse_scheduled_courses(conn)
    print("🚫  Checking impossible courses …")
    impossible = identify_impossible_courses(conn, slot_info, alloc_summary)
    print("🏛️   Analysing venues …")
    venue_data = analyse_venues(conn)
    print("🏫  Building department summary …")
    dept_summary = department_summary(conn)
    conn.close()

    total_courses   = sum(e['total_courses'] for e in alloc_summary)
    total_approved  = sum(e['approved'] for e in alloc_summary)
    total_elective  = sum(e['elective_count'] for e in alloc_summary)

    report = {
        'generated_at': datetime.now().isoformat(),
        'db_type': db_type,
        'summary': {
            'total_programs': len(programs),
            'total_departments': len(dept_summary),
            'total_allocations': total_courses,
            'approved_allocations': total_approved,
            'elective_allocations': total_elective,
            'total_venues': venue_data['total_venues'],
            'total_venue_capacity': venue_data['total_capacity'],
            'scheduled_courses': sched['total_scheduled'],
            'duplicate_groups': len(duplicates),
            'impossible_courses': len(impossible),
            'selection_groups': len(selection_data['groups']),
            'weekly_slots': slot_info['total_weekly_slots'],
        },
        'programs': programs,
        'allocations_by_program_year': alloc_summary,
        'duplicate_codes': duplicates,
        'selection_groups': selection_data,
        'slot_info': slot_info,
        'scheduled': sched,
        'impossible_courses': impossible,
        'venues': venue_data,
        'departments': dept_summary,
    }

    out = os.path.join(BASE_DIR, 'report_data.json')
    with open(out, 'w') as f:
        json.dump(report, f, indent=2, default=str)

    print(f"\n✅  report_data.json written")
    print(f"    Programs:          {len(programs)}")
    print(f"    Allocations:       {total_courses:,}")
    print(f"    Duplicate groups:  {len(duplicates)}")
    print(f"    Venues:            {venue_data['total_venues']}")
    print(f"    Scheduled entries: {sched['total_scheduled']}")
    print(f"    Impossible:        {len(impossible)}")

main()
EXTRACT_PY

  if [[ $? -ne 0 ]]; then
    echo -e "${RED}  ❌  Data extraction failed.${RESET}"; exit 1
  fi
  echo -e "${GREEN}  ✅  Data extraction complete → report_data.json${RESET}"
fi

# =============================================================================
#  STEP 2 — HTML REPORT GENERATION  (embedded Python)
# =============================================================================
if [[ "$DATA_ONLY" == false ]]; then
  echo ""
  echo -e "${BOLD}  ━━━ Step 2 of 2: HTML Report Generation ━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
  echo ""

  $PYTHON - "$SCRIPT_DIR" <<'GENERATE_PY'
#!/usr/bin/env python3
"""Embedded HTML generator — reads report_data.json, writes timetable_report.html"""

import json, os, sys
from collections import defaultdict

BASE_DIR = sys.argv[1]

def load_data():
    path = os.path.join(BASE_DIR, 'report_data.json')
    if not os.path.exists(path):
        sys.exit("❌  report_data.json not found. Run without --html-only first.")
    with open(path) as f:
        return json.load(f)

def build_html(data):
    s        = data['summary']
    slots    = data['slot_info']
    venues   = data['venues']
    sched    = data['scheduled']
    dups     = data['duplicate_codes']
    impossible = data['impossible_courses']
    sel      = data['selection_groups']
    depts    = data['departments']
    allocs   = data['allocations_by_program_year']
    generated = data['generated_at'][:19].replace('T', ' ')
    db_type  = data.get('db_type', 'unknown').upper()

    # Chart datasets
    dept_labels = json.dumps([d['dept_name'] for d in depts])
    dept_alloc  = json.dumps([d['allocations'] for d in depts])
    dept_progs  = json.dumps([d['programs'] for d in depts])
    cap_buckets = venues['capacity_buckets']
    cap_labels  = json.dumps(list(cap_buckets.keys()))
    cap_values  = json.dumps(list(cap_buckets.values()))
    day_dist    = sched['day_distribution']
    day_labels  = json.dumps(list(day_dist.keys()))
    day_values  = json.dumps(list(day_dist.values()))
    approved    = s['approved_allocations']
    total       = s['total_allocations']
    rejected    = sum(e.get('rejected', 0) for e in allocs)
    pending     = total - approved - rejected
    year_counts = defaultdict(int)
    for e in allocs:
        if e['year']:
            year_counts[f"Year {e['year']}"] += e['total_courses']
    year_labels = json.dumps(sorted(year_counts.keys()))
    year_values = json.dumps([year_counts[k] for k in sorted(year_counts.keys())])

    # Duplicate rows
    dup_rows = ''
    for dup in dups:
        codes = ', '.join(f"<code>{v['code']}</code>" for v in dup['variants'])
        names = ' / '.join(v['name'] for v in dup['variants'])
        dup_rows += f"""<tr>
          <td class="font-mono text-sm">{dup['normalized_code']}</td>
          <td>{dup['program']}</td>
          <td class="text-center">{dup['year'] or '—'}</td>
          <td>{codes}</td>
          <td class="text-sm text-muted">{names}</td>
        </tr>"""

    # Impossible rows
    imp_rows = ''
    for c in impossible:
        imp_rows += f"""<tr>
          <td class="font-mono text-sm">{c['course_code']}</td>
          <td>{c['course_name']}</td>
          <td>{c['program']}</td>
          <td class="text-center">{c['year'] or '—'}</td>
          <td class="text-center">{c['students']}</td>
          <td class="text-danger text-sm">{'; '.join(c['reasons'])}</td>
        </tr>"""

    # Over-capacity rows
    oc_rows = ''
    for e in sched['over_capacity']:
        diff = (e['number_of_students'] or 0) - (e['capacity'] or 0)
        oc_rows += f"""<tr>
          <td class="font-mono text-sm">{e['course_code']}</td>
          <td>{e['course_name']}</td>
          <td>{e['venue_code']}</td>
          <td class="text-center">{e['capacity']}</td>
          <td class="text-center">{e['number_of_students']}</td>
          <td class="text-center text-danger font-bold">+{diff}</td>
          <td>{e['day']} {str(e['start_time'])[:5]}</td>
        </tr>"""

    # Venue rows
    venue_rows = ''
    for v in venues['venues'][:50]:
        spec = '<span class="badge badge-spec">Specialized</span>' if v['is_specialized'] else ''
        ws   = '<span class="badge badge-ws">Workshop</span>' if v['is_workshop'] else ''
        venue_rows += f"""<tr>
          <td class="font-mono text-sm">{v['code']}</td>
          <td>{v['building_name'] or '—'}</td>
          <td>{v['faculty_name'] or '—'}</td>
          <td class="text-center">{v['capacity'] or '—'}</td>
          <td class="text-center">{v['exam_capacity'] or '—'}</td>
          <td>{spec}{ws}</td>
        </tr>"""

    # Allocation rows (first 60 entries × 3 courses)
    alloc_rows = ''
    for entry in allocs[:60]:
        for c in entry['courses'][:3]:
            appr = '✅' if c['approved_by_dvc'] else ('❌' if c['rejected_by_dvc'] else '⏳')
            flags = ('🎯' if c['is_elective'] else '') + ('🌙' if c['is_evening_weekend'] else '')
            alloc_rows += f"""<tr>
              <td>{entry['program']}</td>
              <td class="text-center">{entry['year'] or '—'}</td>
              <td class="text-center">{entry['semester'] or '—'}</td>
              <td class="font-mono text-sm">{c['course_code']}</td>
              <td>{c['course_name']}</td>
              <td class="text-center">{c['number_of_students']}</td>
              <td class="text-center">{appr}</td>
              <td class="text-center">{flags}</td>
            </tr>"""

    # Scheduled rows
    sched_rows = ''
    for e in sched['entries'][:80]:
        sched_rows += f"""<tr>
          <td>{e['day']}</td>
          <td>{str(e['start_time'])[:5]}–{str(e['end_time'])[:5]}</td>
          <td class="font-mono text-sm">{e['course_code']}</td>
          <td>{e['course_name']}</td>
          <td>{e['venue_code']}</td>
          <td class="text-center">{e['capacity'] or '—'}</td>
          <td class="text-center">{e['number_of_students'] or '—'}</td>
          <td>{e['program_name'] or '—'}</td>
        </tr>"""

    # Slot pills
    slot_pills = ''.join(f'<span class="slot-pill">{s2}</span>' for s2 in slots['time_slots'])

    # Department rows
    dept_rows = ''.join(
        f"<tr><td>{d['dept_name']}</td><td class='text-center'>{d['programs']}</td>"
        f"<td class='text-center'>{d['allocations']}</td><td class='text-center'>{d['lecturers']}</td></tr>"
        for d in depts
    )

    # Selection group rows
    sel_group_rows = ''.join(
        f"<tr><td>{g['name']}</td><td>{g['dept_name']}</td>"
        f"<td>{g['program_name'] or '—'}</td><td>{g['course_count']}</td></tr>"
        for g in sel['groups']
    )

    sel_base_rows = ''.join(
        f"<tr><td class='font-mono text-sm'>{b['course_code']}</td><td>{b['course_name']}</td>"
        f"<td>{b['program_name']}</td><td class='text-center'>{b['year']}</td>"
        f"<td class='text-center'>{b['semester']}</td><td>{b['dept_name']}</td></tr>"
        for b in sel['base_selections']
    )

    issues_total = len(dups) + len(impossible) + len(sched['over_capacity']) + len(sched['venue_collisions'])
    max_cap      = max((v['capacity'] for v in venues['venues'] if v['capacity']), default=0)
    weekly_cap   = slots['total_weekly_slots'] * venues['total_venues']
    occupancy    = round(sched['total_scheduled'] / max(weekly_cap, 1) * 100, 1)

    dup_badge    = f'<span class="badge-issue">{len(dups)}</span>' if dups else ''
    imp_badge    = f'<span class="badge-issue">{len(impossible)}</span>' if impossible else ''

    # Alerts
    alerts = ''
    if sched['over_capacity']:
        alerts += f'<div class="alert alert-danger"><span class="alert-icon">🔴</span><div><strong>Venue Overflows:</strong> {len(sched["over_capacity"])} course(s) exceed venue capacity. See Timetable Entries.</div></div>'
    if dups:
        alerts += f'<div class="alert alert-warning"><span class="alert-icon">⚠️</span><div><strong>Duplicate Course Codes:</strong> {len(dups)} groups detected. Review Duplicate Codes section.</div></div>'
    if sched['final_count'] == 0 and sched['temp_count'] > 0:
        alerts += f'<div class="alert alert-info"><span class="alert-icon">ℹ️</span><div><strong>No Final Timetable:</strong> {sched["temp_count"]} temp entries exist but the final timetable is empty.</div></div>'
    if not impossible:
        alerts += '<div class="alert alert-success"><span class="alert-icon">✅</span><div><strong>No Impossible Courses:</strong> All courses fit within available venue capacities.</div></div>'

    oc_block = ''
    if sched['over_capacity']:
        oc_block = f'''<div class="alert alert-danger"><span class="alert-icon">🔴</span><div><strong>{len(sched["over_capacity"])} over-capacity assignment(s) detected.</strong></div></div>
        <div class="card"><div class="card-title"><span class="icon">🔴</span> Venues Over Capacity</div>
        <div class="table-wrap"><table><thead><tr>
          <th>Code</th><th>Course</th><th>Venue</th><th>Capacity</th><th>Students</th><th>Overflow</th><th>Slot</th>
        </tr></thead><tbody>{oc_rows}</tbody></table></div></div>'''
    else:
        oc_block = '<div class="alert alert-success"><span class="alert-icon">✅</span><div>All scheduled courses fit within their assigned venue capacities.</div></div>'

    imp_block = ''
    if impossible:
        imp_block = f'''<div class="alert alert-danger"><span class="alert-icon">🔴</span><div><strong>{len(impossible)} course(s)</strong> cannot be scheduled with current venue stock.</div></div>
        <div class="table-wrap"><table><thead><tr>
          <th>Code</th><th>Course</th><th>Program</th><th>Year</th><th>Students</th><th>Reason</th>
        </tr></thead><tbody>{imp_rows}</tbody></table></div>'''
    else:
        imp_block = '<div class="alert alert-success"><span class="alert-icon">✅</span><div>No impossible-to-schedule courses. All courses fit within available venues.</div></div>'

    sel_groups_block = f'''<div class="table-wrap"><table><thead><tr>
      <th>Group Name</th><th>Department</th><th>Program</th><th>Courses</th>
    </tr></thead><tbody>{sel_group_rows}</tbody></table></div>''' if sel['groups'] else \
    '<div class="alert alert-info"><span class="alert-icon">ℹ️</span><div>No selection groups configured yet.</div></div>'

    sel_base_block = f'''<div class="table-wrap"><table><thead><tr>
      <th>Code</th><th>Course Name</th><th>Program</th><th>Year</th><th>Sem</th><th>Dept</th>
    </tr></thead><tbody>{sel_base_rows}</tbody></table></div>''' if sel['base_selections'] else \
    '<div class="alert alert-info"><span class="alert-icon">ℹ️</span><div>No base selection courses configured.</div></div>'

    dup_block = ''
    if dups:
        dup_block = f'''<div class="alert alert-warning"><span class="alert-icon">⚠️</span><div>
          <strong>{len(dups)} duplicate group(s)</strong> — codes like <code>COSC 102</code> / <code>COSC 102B</code>
          in the same program year may cause scheduling conflicts.</div></div>
        <div class="table-wrap"><table><thead><tr>
          <th>Base Code</th><th>Program</th><th>Year</th><th>Variant Codes</th><th>Course Names</th>
        </tr></thead><tbody>{dup_rows}</tbody></table></div>'''
    else:
        dup_block = '<div class="alert alert-success"><span class="alert-icon">✅</span><div>No duplicate course code groups found.</div></div>'

    venue_note = f"<p style='margin-top:10px;color:var(--muted);font-size:12px'>Showing first 50 of {len(venues['venues'])} venues.</p>" \
                 if len(venues['venues']) > 50 else ''

    return f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>University Timetabling — Comprehensive Report</title>
<script src="https://cdn.jsdelivr.net/npm/chart.js@4.4.0/dist/chart.umd.min.js"></script>
<style>
  :root{{--primary:#1e3a5f;--accent:#2563eb;--accent2:#7c3aed;--success:#16a34a;--warning:#d97706;--danger:#dc2626;--light:#f8fafc;--muted:#64748b;--border:#e2e8f0;--card-shadow:0 2px 12px rgba(0,0,0,.08);}}
  *{{box-sizing:border-box;margin:0;padding:0;}}
  body{{font-family:'Segoe UI',system-ui,sans-serif;background:#f1f5f9;color:#1e293b;}}
  .sidebar{{position:fixed;left:0;top:0;height:100vh;width:240px;background:var(--primary);color:#cbd5e1;overflow-y:auto;z-index:100;}}
  .sidebar-logo{{padding:20px 16px 12px;border-bottom:1px solid #2d4f75;}}
  .sidebar-logo h2{{color:#fff;font-size:15px;font-weight:700;line-height:1.3;}}
  .sidebar-logo p{{font-size:11px;color:#94a3b8;margin-top:4px;}}
  .sidebar-nav{{padding:12px 0;}}
  .nav-section{{padding:8px 16px 4px;font-size:10px;font-weight:700;letter-spacing:1px;text-transform:uppercase;color:#475569;}}
  .nav-item{{display:flex;align-items:center;gap:8px;padding:9px 16px;font-size:13px;cursor:pointer;border-left:3px solid transparent;transition:all .15s;text-decoration:none;color:#94a3b8;}}
  .nav-item:hover,.nav-item.active{{background:rgba(255,255,255,.07);border-left-color:#60a5fa;color:#fff;}}
  .nav-item .icon{{font-size:16px;width:20px;text-align:center;}}
  .badge-issue{{background:#dc2626;color:#fff;border-radius:10px;padding:1px 7px;font-size:10px;margin-left:auto;}}
  .main{{margin-left:240px;padding:24px;}}
  .header{{background:linear-gradient(135deg,var(--primary) 0%,#2563eb 100%);color:#fff;border-radius:12px;padding:28px 32px;margin-bottom:24px;}}
  .header h1{{font-size:24px;font-weight:700;}}
  .header p{{opacity:.8;font-size:14px;margin-top:6px;}}
  .header-meta{{display:flex;gap:20px;margin-top:16px;flex-wrap:wrap;}}
  .meta-chip{{background:rgba(255,255,255,.15);border-radius:6px;padding:6px 14px;font-size:12px;}}
  .section{{display:none;}}.section.active{{display:block;}}
  .card{{background:#fff;border-radius:12px;padding:20px;box-shadow:var(--card-shadow);margin-bottom:20px;}}
  .card-title{{font-size:15px;font-weight:700;color:var(--primary);margin-bottom:16px;display:flex;align-items:center;gap:8px;}}
  .card-title .icon{{font-size:18px;}}
  .stats-grid{{display:grid;grid-template-columns:repeat(auto-fill,minmax(170px,1fr));gap:16px;margin-bottom:24px;}}
  .stat-card{{background:#fff;border-radius:12px;padding:20px;box-shadow:var(--card-shadow);text-align:center;}}
  .stat-card .val{{font-size:32px;font-weight:800;color:var(--accent);line-height:1;}}
  .stat-card .lbl{{font-size:12px;color:var(--muted);margin-top:6px;font-weight:600;text-transform:uppercase;letter-spacing:.5px;}}
  .stat-card.warn .val{{color:var(--warning);}}.stat-card.danger .val{{color:var(--danger);}}.stat-card.success .val{{color:var(--success);}}.stat-card.purple .val{{color:var(--accent2);}}
  .charts-grid{{display:grid;grid-template-columns:1fr 1fr;gap:20px;margin-bottom:24px;}}
  .chart-card{{background:#fff;border-radius:12px;padding:20px;box-shadow:var(--card-shadow);}}
  .chart-card h3{{font-size:14px;font-weight:700;color:var(--primary);margin-bottom:14px;}}
  .chart-wrap{{position:relative;height:260px;}}
  @media(max-width:900px){{.charts-grid{{grid-template-columns:1fr;}}}}
  .table-wrap{{overflow-x:auto;}}
  table{{width:100%;border-collapse:collapse;font-size:13px;}}
  th{{background:var(--primary);color:#fff;padding:10px 12px;text-align:left;font-size:11px;text-transform:uppercase;letter-spacing:.5px;white-space:nowrap;}}
  td{{padding:9px 12px;border-bottom:1px solid var(--border);vertical-align:top;}}
  tr:hover td{{background:#f8fafc;}}
  .text-center{{text-align:center;}}.text-danger{{color:var(--danger);}}.text-muted{{color:var(--muted);}}.text-sm{{font-size:12px;}}.font-mono{{font-family:'Courier New',monospace;}}.font-bold{{font-weight:700;}}
  .badge{{display:inline-block;padding:2px 8px;border-radius:10px;font-size:10px;font-weight:700;margin-right:4px;}}
  .badge-spec{{background:#ede9fe;color:#6d28d9;}}.badge-ws{{background:#fef3c7;color:#92400e;}}
  .slots-wrap{{display:flex;flex-wrap:wrap;gap:8px;}}
  .slot-pill{{background:#eff6ff;color:#1d4ed8;border:1px solid #bfdbfe;border-radius:20px;padding:5px 14px;font-size:13px;font-family:monospace;}}
  .alert{{border-radius:10px;padding:14px 18px;margin-bottom:16px;font-size:13px;display:flex;align-items:flex-start;gap:10px;}}
  .alert-icon{{font-size:18px;flex-shrink:0;margin-top:1px;}}
  .alert-success{{background:#dcfce7;border:1px solid #bbf7d0;color:#15803d;}}
  .alert-warning{{background:#fef9c3;border:1px solid #fde68a;color:#92400e;}}
  .alert-danger{{background:#fee2e2;border:1px solid #fecaca;color:#991b1b;}}
  .alert-info{{background:#eff6ff;border:1px solid #bfdbfe;color:#1e40af;}}
  .search-bar{{width:100%;padding:10px 16px;border:1px solid var(--border);border-radius:8px;font-size:14px;margin-bottom:16px;outline:none;transition:border .2s;}}
  .search-bar:focus{{border-color:var(--accent);box-shadow:0 0 0 3px #bfdbfe;}}
  @media print{{.sidebar{{display:none;}}.main{{margin-left:0;}}}}
  .empty-state{{text-align:center;padding:40px;color:var(--muted);}}
</style>
</head>
<body>
<nav class="sidebar">
  <div class="sidebar-logo"><h2>🎓 Timetabling<br>System</h2><p>Comprehensive Report</p></div>
  <div class="sidebar-nav">
    <div class="nav-section">Overview</div>
    <a class="nav-item active" onclick="show('overview')" href="#"><span class="icon">📊</span> Dashboard</a>
    <div class="nav-section">Courses</div>
    <a class="nav-item" onclick="show('allocations')" href="#"><span class="icon">📋</span> Allocations</a>
    <a class="nav-item" onclick="show('duplicates')" href="#"><span class="icon">⚠️</span> Duplicate Codes {dup_badge}</a>
    <a class="nav-item" onclick="show('selection')" href="#"><span class="icon">🎯</span> Selection Groups</a>
    <div class="nav-section">Scheduling</div>
    <a class="nav-item" onclick="show('timeslots')" href="#"><span class="icon">⏰</span> Time Slots</a>
    <a class="nav-item" onclick="show('timetable')" href="#"><span class="icon">📅</span> Timetable Entries</a>
    <a class="nav-item" onclick="show('impossible')" href="#"><span class="icon">🚫</span> Cannot Schedule {imp_badge}</a>
    <div class="nav-section">Venues</div>
    <a class="nav-item" onclick="show('venues')" href="#"><span class="icon">🏛️</span> Venues &amp; Capacity</a>
    <div class="nav-section">Departments</div>
    <a class="nav-item" onclick="show('departments')" href="#"><span class="icon">🏫</span> Departments</a>
  </div>
</nav>
<main class="main">
  <div class="header">
    <h1>University Timetabling — Comprehensive Report</h1>
    <p>Automated analysis of all course allocations, venues, schedules and conflicts.</p>
    <div class="header-meta">
      <div class="meta-chip">📅 Generated: {generated}</div>
      <div class="meta-chip">🗄️ DB: {db_type}</div>
      <div class="meta-chip">⚠️ Issues found: {issues_total}</div>
    </div>
  </div>

  <!-- OVERVIEW -->
  <div id="sec-overview" class="section active">
    <div class="stats-grid">
      <div class="stat-card"><div class="val">{s['total_programs']}</div><div class="lbl">Programs</div></div>
      <div class="stat-card"><div class="val">{s['total_departments']}</div><div class="lbl">Departments</div></div>
      <div class="stat-card"><div class="val">{s['total_allocations']:,}</div><div class="lbl">Allocations</div></div>
      <div class="stat-card success"><div class="val">{s['approved_allocations']:,}</div><div class="lbl">Approved</div></div>
      <div class="stat-card purple"><div class="val">{s['elective_allocations']:,}</div><div class="lbl">Electives</div></div>
      <div class="stat-card"><div class="val">{s['total_venues']}</div><div class="lbl">Venues</div></div>
      <div class="stat-card"><div class="val">{s['total_venue_capacity']:,}</div><div class="lbl">Total Capacity</div></div>
      <div class="stat-card"><div class="val">{s['scheduled_courses']}</div><div class="lbl">Scheduled</div></div>
      <div class="stat-card warn"><div class="val">{s['duplicate_groups']}</div><div class="lbl">Duplicate Code Groups</div></div>
      <div class="stat-card {'danger' if s['impossible_courses'] else 'success'}"><div class="val">{s['impossible_courses']}</div><div class="lbl">Cannot Schedule</div></div>
      <div class="stat-card"><div class="val">{s['weekly_slots']}</div><div class="lbl">Weekly Slots</div></div>
      <div class="stat-card"><div class="val">{s['selection_groups']}</div><div class="lbl">Selection Groups</div></div>
    </div>
    {alerts}
    <div class="charts-grid">
      <div class="chart-card"><h3>📊 Allocations by Department (Top 15)</h3><div class="chart-wrap"><canvas id="deptAllocChart"></canvas></div></div>
      <div class="chart-card"><h3>✅ Approval Status</h3><div class="chart-wrap"><canvas id="approvalChart"></canvas></div></div>
      <div class="chart-card"><h3>🏛️ Venue Capacity Buckets</h3><div class="chart-wrap"><canvas id="capChart"></canvas></div></div>
      <div class="chart-card"><h3>📅 Scheduled Courses by Day</h3><div class="chart-wrap"><canvas id="dayChart"></canvas></div></div>
      <div class="chart-card"><h3>📚 Courses by Year Level</h3><div class="chart-wrap"><canvas id="yearChart"></canvas></div></div>
      <div class="chart-card"><h3>🏫 Programs per Department</h3><div class="chart-wrap"><canvas id="progDeptChart"></canvas></div></div>
    </div>
  </div>

  <!-- ALLOCATIONS -->
  <div id="sec-allocations" class="section">
    <div class="card">
      <div class="card-title"><span class="icon">📋</span> Course Allocations by Program &amp; Year</div>
      <input class="search-bar" type="text" id="allocSearch" placeholder="🔍 Filter by program, course code, or name…" oninput="filterTable('allocTable',this.value)">
      <div class="table-wrap">
        <table id="allocTable">
          <thead><tr><th>Program</th><th>Year</th><th>Sem</th><th>Code</th><th>Course Name</th><th>Students</th><th>Status</th><th>Flags</th></tr></thead>
          <tbody>{alloc_rows}</tbody>
        </table>
      </div>
      <p style="margin-top:10px;color:var(--muted);font-size:12px">Showing first 60 program entries × up to 3 courses each. Full data in report_data.json.</p>
    </div>
  </div>

  <!-- DUPLICATES -->
  <div id="sec-duplicates" class="section">
    <div class="card">
      <div class="card-title"><span class="icon">⚠️</span> Duplicate Course Codes in Same Program Year</div>
      {dup_block}
    </div>
  </div>

  <!-- SELECTION GROUPS -->
  <div id="sec-selection" class="section">
    <div class="card">
      <div class="card-title"><span class="icon">🎯</span> Selection Groups (Elective Groups)</div>
      {sel_groups_block}
    </div>
    <div class="card">
      <div class="card-title"><span class="icon">📚</span> Base Selection Courses</div>
      {sel_base_block}
    </div>
  </div>

  <!-- TIME SLOTS -->
  <div id="sec-timeslots" class="section">
    <div class="card">
      <div class="card-title"><span class="icon">⏰</span> Timetable Configuration &amp; Available Slots</div>
      <div class="stats-grid" style="grid-template-columns:repeat(4,1fr);margin-bottom:20px;">
        <div class="stat-card"><div class="val">{slots['config']['start_time'][:5]}</div><div class="lbl">Start Time</div></div>
        <div class="stat-card"><div class="val">{slots['config']['end_time'][:5]}</div><div class="lbl">End Time</div></div>
        <div class="stat-card"><div class="val">{slots['config']['slot_size']}h</div><div class="lbl">Slot Size</div></div>
        <div class="stat-card"><div class="val">{slots['total_weekly_slots']}</div><div class="lbl">Weekly Slots</div></div>
      </div>
      <h3 style="font-size:14px;font-weight:700;color:var(--primary);margin-bottom:12px">📆 Working Days: {', '.join(slots['working_days'])}</h3>
      <h3 style="font-size:14px;font-weight:700;color:var(--primary);margin-bottom:10px">⏱️ Time Slots per Day ({slots['slots_per_day']} slots × {len(slots['working_days'])} days = {slots['total_weekly_slots']} total)</h3>
      <div class="slots-wrap">{slot_pills}</div>
      <div style="margin-top:24px;">
        <div class="alert alert-info">
          <span class="alert-icon">📊</span>
          <div><strong>Scheduling Capacity Analysis:</strong><br>
          <strong>{slots['total_weekly_slots']} weekly slots</strong> × <strong>{venues['total_venues']} venues</strong>
          = <strong>{weekly_cap:,} course-venue combinations</strong> per week.
          Currently <strong>{sched['total_scheduled']}</strong> used ({occupancy}% occupancy).</div>
        </div>
      </div>
    </div>
  </div>

  <!-- TIMETABLE -->
  <div id="sec-timetable" class="section">
    <div class="stats-grid" style="grid-template-columns:repeat(4,1fr);">
      <div class="stat-card"><div class="val">{sched['temp_count']}</div><div class="lbl">Temp Entries</div></div>
      <div class="stat-card"><div class="val">{sched['final_count']}</div><div class="lbl">Final Entries</div></div>
      <div class="stat-card {'danger' if sched['over_capacity'] else 'success'}"><div class="val">{len(sched['over_capacity'])}</div><div class="lbl">Over Capacity</div></div>
      <div class="stat-card {'danger' if sched['venue_collisions'] else 'success'}"><div class="val">{len(sched['venue_collisions'])}</div><div class="lbl">Slot Collisions</div></div>
    </div>
    {oc_block}
    <div class="card">
      <div class="card-title"><span class="icon">📅</span> Scheduled Timetable Entries</div>
      <input class="search-bar" type="text" id="schedSearch" placeholder="🔍 Filter by day, code, venue, program…" oninput="filterTable('schedTable',this.value)">
      <div class="table-wrap">
        <table id="schedTable">
          <thead><tr><th>Day</th><th>Time</th><th>Code</th><th>Course</th><th>Venue</th><th>Cap</th><th>Students</th><th>Program</th></tr></thead>
          <tbody>{sched_rows}</tbody>
        </table>
      </div>
      {'<div class="empty-state"><span style="font-size:48px;display:block;margin-bottom:10px">📭</span>No timetable entries found.</div>' if not sched['entries'] else ''}
    </div>
  </div>

  <!-- IMPOSSIBLE -->
  <div id="sec-impossible" class="section">
    <div class="card">
      <div class="card-title"><span class="icon">🚫</span> Courses Impossible / Hard to Schedule</div>
      {imp_block}
      <div style="margin-top:20px;">
        <div class="alert alert-info">
          <span class="alert-icon">📏</span>
          <div><strong>Largest available venue:</strong> {max_cap:,} students<br>
          <strong>Total venues:</strong> {venues['total_venues']} | <strong>Specialised:</strong> {venues['specialized_count']} | <strong>Workshops:</strong> {venues['workshop_count']}</div>
        </div>
      </div>
    </div>
  </div>

  <!-- VENUES -->
  <div id="sec-venues" class="section">
    <div class="stats-grid" style="grid-template-columns:repeat(4,1fr);">
      <div class="stat-card"><div class="val">{venues['total_venues']}</div><div class="lbl">Total Venues</div></div>
      <div class="stat-card"><div class="val">{venues['total_capacity']:,}</div><div class="lbl">Total Capacity</div></div>
      <div class="stat-card purple"><div class="val">{venues['specialized_count']}</div><div class="lbl">Specialized</div></div>
      <div class="stat-card warn"><div class="val">{venues['workshop_count']}</div><div class="lbl">Workshops</div></div>
    </div>
    <div class="card">
      <div class="card-title"><span class="icon">🏛️</span> Venue List (by Capacity)</div>
      <input class="search-bar" type="text" id="venueSearch" placeholder="🔍 Filter by code, building, faculty…" oninput="filterTable('venueTable',this.value)">
      <div class="table-wrap">
        <table id="venueTable">
          <thead><tr><th>Code</th><th>Building</th><th>Faculty</th><th>Capacity</th><th>Exam Cap</th><th>Flags</th></tr></thead>
          <tbody>{venue_rows}</tbody>
        </table>
      </div>
      {venue_note}
    </div>
  </div>

  <!-- DEPARTMENTS -->
  <div id="sec-departments" class="section">
    <div class="card">
      <div class="card-title"><span class="icon">🏫</span> Department Summary</div>
      <div class="table-wrap">
        <table>
          <thead><tr><th>Department</th><th>Programs</th><th>Allocations</th><th>Lecturers</th></tr></thead>
          <tbody>{dept_rows}</tbody>
        </table>
      </div>
    </div>
  </div>

</main>
<script>
const sections=['overview','allocations','duplicates','selection','timeslots','timetable','impossible','venues','departments'];
function show(id){{
  sections.forEach(s=>document.getElementById('sec-'+s).classList.remove('active'));
  document.querySelectorAll('.nav-item').forEach(el=>el.classList.remove('active'));
  document.getElementById('sec-'+id).classList.add('active');
  event&&event.target.closest('.nav-item')?.classList.add('active');
}}
function filterTable(tableId,query){{
  const q=query.toLowerCase();
  document.getElementById(tableId).querySelectorAll('tbody tr').forEach(row=>{{
    row.style.display=row.textContent.toLowerCase().includes(q)?'':'none';
  }});
}}
const palette=['#2563eb','#7c3aed','#db2777','#ea580c','#16a34a','#0891b2','#d97706','#6366f1','#10b981','#f59e0b','#ef4444','#8b5cf6','#06b6d4','#84cc16','#ec4899'];
window.addEventListener('DOMContentLoaded',()=>{{
  const dL={dept_labels},dA={dept_alloc};
  const top15=dA.map((v,i)=>({{v,i}})).sort((a,b)=>b.v-a.v).slice(0,15).map(x=>x.i);
  new Chart(document.getElementById('deptAllocChart'),{{type:'bar',data:{{labels:top15.map(i=>dL[i]),datasets:[{{label:'Allocations',data:top15.map(i=>dA[i]),backgroundColor:palette,borderRadius:6}}]}},options:{{responsive:true,maintainAspectRatio:false,plugins:{{legend:{{display:false}}}},scales:{{x:{{ticks:{{maxRotation:45,font:{{size:10}}}}}}}}}}}}});
  new Chart(document.getElementById('approvalChart'),{{type:'doughnut',data:{{labels:['Approved','Rejected','Pending'],datasets:[{{data:[{approved},{rejected},{pending}],backgroundColor:['#16a34a','#dc2626','#d97706'],borderWidth:2,borderColor:'#fff'}}]}},options:{{responsive:true,maintainAspectRatio:false,plugins:{{legend:{{position:'bottom'}}}}}}}});
  new Chart(document.getElementById('capChart'),{{type:'bar',data:{{labels:{cap_labels},datasets:[{{label:'Venues',data:{cap_values},backgroundColor:palette,borderRadius:6}}]}},options:{{responsive:true,maintainAspectRatio:false,plugins:{{legend:{{display:false}}}}}}}});
  new Chart(document.getElementById('dayChart'),{{type:'bar',data:{{labels:{day_labels},datasets:[{{label:'Sessions',data:{day_values},backgroundColor:palette,borderRadius:6}}]}},options:{{responsive:true,maintainAspectRatio:false,plugins:{{legend:{{display:false}}}}}}}});
  new Chart(document.getElementById('yearChart'),{{type:'bar',data:{{labels:{year_labels},datasets:[{{label:'Courses',data:{year_values},backgroundColor:palette,borderRadius:6}}]}},options:{{responsive:true,maintainAspectRatio:false,plugins:{{legend:{{display:false}}}}}}}});
  const pL={dept_labels},pV={dept_progs};
  const top12=pV.map((v,i)=>({{v,i}})).sort((a,b)=>b.v-a.v).slice(0,12).map(x=>x.i);
  new Chart(document.getElementById('progDeptChart'),{{type:'bar',data:{{labels:top12.map(i=>pL[i]),datasets:[{{label:'Programs',data:top12.map(i=>pV[i]),backgroundColor:palette,borderRadius:6}}]}},options:{{responsive:true,maintainAspectRatio:false,indexAxis:'y',plugins:{{legend:{{display:false}}}},scales:{{y:{{ticks:{{font:{{size:10}}}}}}}}}}}}});
}});
</script>
</body>
</html>"""

def main():
    print("\n🎨  Generating HTML report …")
    data = load_data()
    html = build_html(data)
    out  = os.path.join(BASE_DIR, 'timetable_report.html')
    with open(out, 'w', encoding='utf-8') as f:
        f.write(html)
    size = os.path.getsize(out) // 1024
    print(f"✅  timetable_report.html saved ({size} KB)")

main()
GENERATE_PY

  if [[ $? -ne 0 ]]; then
    echo -e "${RED}  ❌  HTML generation failed.${RESET}"; exit 1
  fi
  echo -e "${GREEN}  ✅  HTML report ready → timetable_report.html${RESET}"
fi

# =============================================================================
#  SUMMARY
# =============================================================================
echo ""
echo -e "${BOLD}${GREEN}╔══════════════════════════════════════════════════════════════╗${RESET}"
echo -e "${BOLD}${GREEN}║  ✅  Report Generation Complete!                              ║${RESET}"
echo -e "${BOLD}${GREEN}╚══════════════════════════════════════════════════════════════╝${RESET}"
echo ""

[[ -f "$SCRIPT_DIR/report_data.json" ]] && \
  echo -e "  📄  Data file:   ${CYAN}$SCRIPT_DIR/report_data.json${RESET}  ($(du -sh "$SCRIPT_DIR/report_data.json" | cut -f1))"
[[ -f "$SCRIPT_DIR/timetable_report.html" ]] && \
  echo -e "  🌐  HTML report: ${CYAN}$SCRIPT_DIR/timetable_report.html${RESET}  ($(du -sh "$SCRIPT_DIR/timetable_report.html" | cut -f1))"

# Print key findings
if [[ -f "$SCRIPT_DIR/report_data.json" ]]; then
  echo ""
  echo -e "${BOLD}  📊  Key Findings:${RESET}"
  $PYTHON - "$SCRIPT_DIR" <<'SUMMARY_PY'
import json, sys, os
try:
    with open(os.path.join(sys.argv[1], 'report_data.json')) as f:
        d = json.load(f)
    s = d['summary']
    print(f"     • Programs:              {s['total_programs']}")
    print(f"     • Departments:           {s['total_departments']}")
    print(f"     • Course Allocations:    {s['total_allocations']:,}")
    print(f"     • Approved:              {s['approved_allocations']:,}")
    print(f"     • Elective courses:      {s['elective_allocations']:,}")
    print(f"     • Total venues:          {s['total_venues']}  (capacity: {s['total_venue_capacity']:,})")
    print(f"     • Scheduled entries:     {s['scheduled_courses']}")
    print(f"     • Duplicate code groups: {s['duplicate_groups']}")
    print(f"     • Impossible courses:    {s['impossible_courses']}")
    print(f"     • Weekly time slots:     {s['weekly_slots']}")
    print(f"     • Selection groups:      {len(d['selection_groups']['groups'])}")
    oc = d['scheduled']['over_capacity']
    if oc:
        print(f"  ⚠️   Over-capacity:          {len(oc)}")
    dups = d['duplicate_codes']
    if dups:
        print(f"  ⚠️   Duplicate groups:")
        for dup in dups[:5]:
            codes = ', '.join(v['code'] for v in dup['variants'])
            print(f"        - {dup['program']} Y{dup['year']}: {codes}")
        if len(dups) > 5:
            print(f"        … and {len(dups)-5} more (see report)")
except Exception as e:
    print(f"     (Could not parse summary: {e})")
SUMMARY_PY
fi

# Open in browser
if [[ "$NO_OPEN" == false && "$DATA_ONLY" == false && -f "$SCRIPT_DIR/timetable_report.html" ]]; then
  HTML_PATH="$SCRIPT_DIR/timetable_report.html"
  echo ""
  echo -e "  🌐  Opening report in browser …"
  if   command -v xdg-open &>/dev/null; then xdg-open "file://$HTML_PATH" 2>/dev/null &
  elif command -v open     &>/dev/null; then open      "file://$HTML_PATH" 2>/dev/null &
  elif command -v start    &>/dev/null; then start     "file://$HTML_PATH" 2>/dev/null &
  else
    echo -e "${YELLOW}  ⚠️  No browser opener found. Open manually:${RESET}"
    echo -e "       file://$HTML_PATH"
  fi
fi

echo ""
echo -e "${CYAN}  ⏱️  Finished at: $(date '+%Y-%m-%d %H:%M:%S')${RESET}"
echo ""