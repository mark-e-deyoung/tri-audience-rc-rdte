#!/usr/bin/env python3
"""Check file topology, scheme and reference identities only; NOT Swift compilation."""
from pathlib import Path
import re
import xml.etree.ElementTree as ET

root = Path(__file__).resolve().parent
proj = root / 'PracticeApp.xcodeproj/project.pbxproj'
text = proj.read_text()
ids = re.findall(r'\b[A-F0-9]{24}\b', text)
assert ids, 'No project IDs'
defs = re.findall(r'^\s*([A-F0-9]{24})\s*=\s*\{\s*isa\s*=', text, re.M)
assert len(defs) == len(set(defs)), 'Duplicate object IDs'
assert set(ids) <= set(defs), f'Missing object refs: {set(ids)-set(defs)}'
assert text.count('{') == text.count('}') and text.count('(') == text.count(')'), 'Unbalanced project delimiters'
scheme = ET.parse(root / 'PracticeApp.xcodeproj/xcshareddata/xcschemes/PracticeApp.xcscheme').getroot()
refs = scheme.findall('.//BuildableReference')
assert len(refs) == 3 and all(ref.get('BlueprintIdentifier') in defs for ref in refs)
assert scheme.find('./TestAction/Testables/TestableReference') is not None
app = (root / 'PracticeApp/PracticeApp.swift').read_text()
tests = (root / 'PracticeAppUITests/PracticeAppUITests.swift').read_text()
assert 'var report' in app and 'applyFixtureTranscript' in app and 'minHeight: 44' in app
assert 'state-report' in app and 'state-report' in tests
assert set(re.findall(r'func (test\w+)\(', tests)) == {
    'testOwnedTouchAndFabricatedTranscriptSameGoal',
    'testPauseAndStopHoldInOwnedFixture',
    'testReadableNamedControls',
}
assert not any(item in app for item in ('URLSession', 'AVAudioRecorder', 'UIApplication.shared.open', 'WebView', 'WKWebView'))
print(f'STATIC PASS: {len(defs)} project object definitions, {len(refs)} scheme references, 3 candidate test methods; no compiler or simulator evidence')
