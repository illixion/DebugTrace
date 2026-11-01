"""Compiler-backed coverage for explicit native entry boundaries."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from test_debugtrace_inject import inject

BOUNDARY = '''@_silgen_name("debugtrace_entry_test")
@inline(never)
@_optimize(none)
public func value(_ x: Int) -> Int { x + 1 }
'''


class EntryBackendTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tool = inject.rewriter()

    def rewrite(self, old, new):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            (base / 'old.swift').write_text(old)
            (base / 'new.swift').write_text(new)
            result = subprocess.run([self.tool, '--old', str(base/'old.swift'), '--new', str(base/'new.swift'),
                '--module', 'EntryApp', '--source-file', 'Entry.swift', '--out', str(base/'out.swift'),
                '--backend', 'apparition'], capture_output=True, text=True, check=True)
            return json.loads(result.stdout), (base/'out.swift').read_text()

    def test_generates_a_native_replacement_without_dynamic_flags(self):
        report, source = self.rewrite(BOUNDARY, BOUNDARY.replace('x + 1', 'x + 7'))
        self.assertTrue(report['hasPatch'], report)
        self.assertEqual(report['entries'][0]['symbol'], 'debugtrace_entry_test')
        self.assertNotIn('_dynamicReplacement', source)
        self.assertIn('@_optimize(none)', source)
        self.assertNotIn('@_silgen_name("debugtrace_entry_test")', source)
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            (base/'Entry.swift').write_text(BOUNDARY)
            subprocess.run(['xcrun', 'swiftc', '-O', '-enable-testing', '-Xfrontend', '-enable-private-imports',
                '-emit-library', '-emit-module', '-module-name', 'EntryApp', str(base/'Entry.swift'),
                '-o', str(base/'EntryApp.dylib'), '-emit-module-path', str(base/'EntryApp.swiftmodule')], check=True, capture_output=True)
            entries = inject.product_entries(folder)
            self.assertEqual(len(entries['debugtrace_entry_test']['bytes']), 16)
            (base/'Patch.swift').write_text(source)
            result = subprocess.run(['xcrun', 'swiftc', '-O', '-enable-testing', '-Xfrontend', '-enable-private-imports',
                '-I', folder, '-emit-library', '-module-name', 'EntryPatch', str(base/'Patch.swift'),
                '-Xlinker', '-undefined', '-Xlinker', 'dynamic_lookup', '-o', str(base/'Patch.dylib')], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_unmarked_functions_and_layout_or_signature_changes(self):
        plain = 'func value(_ x: Int) -> Int { x + 1 }'
        for old, new in [(plain, plain.replace('+ 1', '+ 7')),
                         (BOUNDARY, BOUNDARY.replace('Int) ->', 'UInt) ->')),
                         (BOUNDARY, BOUNDARY + '\nstruct NewType { var x = 1 }'),
                         (BOUNDARY.replace('@_optimize(none)', ''), BOUNDARY.replace('@_optimize(none)', '').replace('+ 1', '+ 7'))]:
            report, _ = self.rewrite(old, new)
            self.assertFalse(report['hasPatch'], report)
            self.assertTrue(report['unpatchable'], report)

    def test_rejects_attribute_changes_even_when_only_the_body_would_patch(self):
        report, _ = self.rewrite(BOUNDARY, BOUNDARY.replace('@inline(never)', '@inline(__always)').replace('+ 1', '+ 7'))
        self.assertFalse(report['hasPatch'])
        self.assertTrue(report['unpatchable'])

    def test_a_new_type_generation_can_be_used_by_an_entry_boundary(self):
        new = BOUNDARY.replace('x + 1', 'GenerationTwo().apply(x)') + '\nstruct GenerationTwo { func apply(_ x: Int) -> Int { x + 7 } }'
        report, source = self.rewrite(BOUNDARY, new)
        self.assertTrue(report['hasPatch'], report)
        self.assertIn('T:GenerationTwo', report['defines'])
        self.assertIn('struct GenerationTwo', source)

    def test_state_generations_do_not_allow_changing_a_loaded_payload_layout(self):
        old = BOUNDARY + '\nstruct StateV1 { var total: Int }\n'
        for shape in ['var total: Int; var steps: Int', 'var total: String']:
            with self.subTest(shape=shape):
                new = old.replace('var total: Int', shape).replace('x + 1', 'x + 7')
                report, _ = self.rewrite(old, new)
                self.assertFalse(report['hasPatch'], report)
                self.assertTrue(any('layouts' in item['reason'] for item in report['unpatchable']), report)

    def test_value_receiver_methods_keep_their_receiver_convention(self):
        for modifier in ['', 'mutating ', 'static ']:
            boundary = BOUNDARY.replace('public func', 'public ' + modifier + 'func')
            old = 'public struct Counter {\n' + boundary + '\n}'
            report, source = self.rewrite(old, old.replace('x + 1', 'x + 7'))
            self.assertTrue(report['hasPatch'], report)
            self.assertIn('extension Counter', source)
            if modifier:
                self.assertIn(modifier + 'func', source)
            with tempfile.TemporaryDirectory() as folder:
                base = Path(folder)
                (base/'Entry.swift').write_text(old)
                result = subprocess.run(['xcrun', 'swiftc', '-O', '-enable-testing', '-Xfrontend', '-enable-private-imports',
                    '-emit-library', '-emit-module', '-module-name', 'EntryApp', str(base/'Entry.swift'),
                    '-o', str(base/'EntryApp.dylib'), '-emit-module-path', str(base/'EntryApp.swiftmodule')], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                (base/'Patch.swift').write_text(source)
                result = subprocess.run(['xcrun', 'swiftc', '-O', '-I', folder, '-emit-library', '-module-name', 'EntryPatch',
                    str(base/'Patch.swift'), '-Xlinker', '-undefined', '-Xlinker', 'dynamic_lookup', '-o', str(base/'Patch.dylib')], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_reference_and_generic_receivers_remain_refused(self):
        for header in ['public class Counter', 'public struct Counter<T>', 'public struct Counter: Sendable']:
            old = header + ' {\n' + BOUNDARY + '\n}'
            report, _ = self.rewrite(old, old.replace('x + 1', 'x + 7'))
            self.assertFalse(report['hasPatch'], report)
            self.assertTrue(report['unpatchable'])
