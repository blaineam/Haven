"""Name the Android tests that failed, from Gradle's JUnit files (its console only says "There were failing tests")."""
import glob, sys, xml.etree.ElementTree as ET
n = bad = 0
for f in glob.glob(sys.argv[1] + '/app/build/outputs/androidTest-results/**/*.xml', recursive=True) + glob.glob(sys.argv[1] + '/app/build/test-results/**/*.xml', recursive=True):
    try: root = ET.parse(f).getroot()
    except ET.ParseError: continue
    for c in root.iter('testcase'):
        n += 1
        for k in ('failure', 'error'):
            e = c.find(k)
            if e is not None:
                bad += 1
                print(f"FAILED {c.get('classname')}#{c.get('name')} ({c.get('time')}s)\n" + '\n'.join((e.text or e.get('message') or '').splitlines()[:14])[:1800] + '\n')
print(f'{n} tests, {bad} failed')
