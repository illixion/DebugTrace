"""Recompile a closed optimized helper graph without trusting optimizer remarks."""
import ctypes
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from test_debugtrace_inject import inject
from implementation_audit import audit_sil

GROUP = '''private enum DebugTraceImplementationMath {
    @inline(__always)
    static func leaf(_ value: Int) -> Int { value &* 3 }
    static func caller(_ value: Int) -> Int { leaf(value) &+ 1 }
}
@_silgen_name("debugtrace_entry_group_first")
@inline(never)
@_optimize(none)
public func first(_ value: Int, _ offset: Int) -> Int { DebugTraceImplementationMath.caller(value) &+ offset }
@_silgen_name("debugtrace_entry_group_second")
@inline(never)
@_optimize(none)
public func second(_ value: Int, _ offset: Int) -> Int { DebugTraceImplementationMath.caller(value) &+ offset &+ 100 }
'''


class ImplementationGroupTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls): cls.tool = inject.rewriter()

    def rewrite(self, old, new, folder):
        base = Path(folder)
        (base/'Old.swift').write_text(old)
        (base/'New.swift').write_text(new)
        result = subprocess.run([self.tool, '--old', str(base/'Old.swift'), '--new', str(base/'New.swift'),
            '--module', 'GroupHost', '--source-file', 'Group.swift', '--out', str(base/'Patch.swift'),
            '--backend', 'apparition'], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout), (base/'Patch.swift').read_text()

    def test_a_helper_edit_recompiles_every_boundary_and_uses_only_new_helpers(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            report, patch = self.rewrite(GROUP, GROUP.replace('value &* 3', 'value &* 7'), folder)
            self.assertTrue(report['hasPatch'], report)
            self.assertEqual(len(report['entries']), 2)
            self.assertEqual(report['recompiled'], ['first(_:_:)', 'second(_:_:)'])
            self.assertIn('private enum DebugTraceImplementationMath', patch)
            self.assertNotIn('@_optimize(none)', patch)
            self.assertIn('@inline(never)', patch)
            (base/'Group.swift').write_text(GROUP)
            flags = ['-O', '-enable-testing', '-Xfrontend', '-enable-private-imports']
            subprocess.run(['xcrun', 'swiftc', *flags, '-emit-library', '-emit-module', '-module-name', 'GroupHost',
                str(base/'Group.swift'), '-o', str(base/'Host.dylib'), '-emit-module-path', str(base/'GroupHost.swiftmodule')], check=True, capture_output=True)
            self.assertEqual(len(inject.product_entries(folder)), 2)
            subprocess.run(['xcrun', 'swiftc', *flags, '-emit-silgen', '-I', folder, '-module-name', 'FreshGroup',
                str(base/'Patch.swift'), '-o', str(base/'Group.sil')], check=True, capture_output=True)
            self.assertEqual(audit_sil((base/'Group.sil').read_text(), 'FreshGroup'), [])
            subprocess.run(['xcrun', 'swiftc', *flags, '-emit-sil', '-I', folder, '-module-name', 'FreshGroup',
                str(base/'Patch.swift'), '-o', str(base/'Optimized.sil')], check=True, capture_output=True)
            optimized = (base/'Optimized.sil').read_text()
            self.assertNotRegex(optimized, r'function_ref\s+@[^\s:]*4leaf')
            self.assertNotRegex(optimized, r'function_ref\s+@[^\s:]*6caller')

            patch += '\n@_cdecl("group_test_result")\npublic func result(_ x: Int) -> Int { ' + report['entries'][0]['replacement'] + '(x, 0) }\n'
            (base/'Patch.swift').write_text(patch)
            subprocess.run(['xcrun', 'swiftc', *flags, '-emit-library', '-I', folder, '-module-name', 'FreshGroup',
                str(base/'Patch.swift'), '-Xlinker', '-undefined', '-Xlinker', 'dynamic_lookup', '-o', str(base/'Patch.dylib')], check=True, capture_output=True)
            library = ctypes.CDLL(str(base/'Patch.dylib'))
            function = library.group_test_result
            function.argtypes, function.restype = [ctypes.c_longlong], ctypes.c_longlong
            self.assertEqual(function(10), 71)

    def test_private_helpers_can_branch_on_scalar_inputs(self):
        branches = (
            'if value < 0 { return 0 }; return value &* 3',
            'switch value { case -1: return 0; default: return value &* 3 }',
        )
        for branch in branches:
            with self.subTest(branch=branch), tempfile.TemporaryDirectory() as folder:
                source = GROUP.replace('value &* 3', branch, 1)
                base = Path(folder)
                (base/'Group.swift').write_text(source)
                sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
                sil = subprocess.check_output(['xcrun', 'swiftc', '-O', '-emit-silgen', '-module-name', 'GroupHost',
                    '-sdk', sdk, '-target', 'arm64-apple-macosx14.0', str(base/'Group.swift')], text=True)
                rejected = audit_sil(sil, 'GroupHost', expected_entries={
                    'debugtrace_entry_group_first', 'debugtrace_entry_group_second'})
                self.assertEqual(rejected, [])

    def test_refuses_open_graphs_state_callbacks_and_unsupported_root_signatures(self):
        bad = [GROUP.replace('value &* 3', 'external(value)'),
               GROUP.replace('value &* 3', '{ value &* 3 }()'),
               GROUP.replace('    @inline(__always)', '    static var stored = 0\n    @inline(__always)'),
               GROUP.replace('public func first(_ value: Int,', 'public func first(_ value: Int = 10,'),
               GROUP + '\nfunc unmarked(_ x: Int) -> Int { x }',
               GROUP.replace('value &* 3', 'pass(leaf)'),
               GROUP.replace('value &* 3', 'externalState &+ value')]
        for source in bad:
            with self.subTest(source=source), tempfile.TemporaryDirectory() as folder:
                report, _ = self.rewrite(source, source.replace('value &+ 1', 'value &+ 2').replace('leaf(value) &+ 1', 'leaf(value) &+ 2'), folder)
                self.assertFalse(report['hasPatch'], report)
                self.assertTrue(report['unpatchable'])

    def test_semantic_audit_rejects_application_calls_and_global_state(self):
        text = '  %0 = function_ref @$s8Original3fooyS2iF : $@convention(thin) (Int) -> Int\n'
        self.assertTrue(audit_sil(text, 'FreshGroup'))
        text = '  %0 = global_addr @$s8Original5stateSivp : $*Int\n'
        self.assertTrue(audit_sil(text, 'FreshGroup'))

    def test_semantic_audit_catches_an_imported_operator_hidden_behind_scalar_syntax(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            report, patch = self.rewrite(GROUP, GROUP.replace('value &* 3', 'value &* 7'), folder)
            self.assertTrue(report['hasPatch'], report)
            (base/'Group.swift').write_text(GROUP)
            (base/'Operator.swift').write_text('public func &* (lhs: Int, rhs: Int) -> Int { lhs &+ rhs }\n')
            flags = ['-O', '-enable-testing', '-Xfrontend', '-enable-private-imports']
            result = subprocess.run(['xcrun', 'swiftc', *flags, '-emit-library', '-emit-module', '-module-name', 'GroupHost',
                str(base/'Group.swift'), str(base/'Operator.swift'), '-o', str(base/'Host.dylib'),
                '-emit-module-path', str(base/'GroupHost.swiftmodule')], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = subprocess.run(['xcrun', 'swiftc', *flags, '-emit-silgen', '-I', folder, '-module-name', 'FreshGroup',
                str(base/'Patch.swift'), '-o', str(base/'Group.sil')], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(audit_sil((base/'Group.sil').read_text(), 'FreshGroup'))

    def test_private_helper_signatures_can_change_but_old_stateful_groups_are_rejected(self):
        new = GROUP.replace('leaf(_ value: Int)', 'leaf(_ value: Int, _ bias: Int)').replace('value &* 3', '(value &* 3) &+ bias').replace('leaf(value) &+ 1', 'leaf(value, 2) &+ 1')
        with tempfile.TemporaryDirectory() as folder:
            report, source = self.rewrite(GROUP, new, folder)
            self.assertTrue(report['hasPatch'], report)
            self.assertEqual(len(report['recompiled']), 2)
            self.assertIn('leaf(value, 2)', source)
        old = GROUP.replace('    @inline(__always)', '    static var state = 0\n    @inline(__always)')
        with tempfile.TemporaryDirectory() as folder:
            report, _ = self.rewrite(old, GROUP, folder)
            self.assertFalse(report['hasPatch'])
            self.assertTrue(report['unpatchable'])

    def test_string_group_remains_self_contained_and_runs_the_new_implementation(self):
        old = '''private enum DebugTraceImplementationText {
    static func decorate(_ text: String) -> String { "old:" + text }
}
@_silgen_name("debugtrace_entry_group_text")
@inline(never)
@_optimize(none)
public func render(_ text: String, _ suffix: String) -> String { DebugTraceImplementationText.decorate(text) + suffix }
'''
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            report, patch = self.rewrite(old, old.replace('"old:"', '"new:"'), folder)
            self.assertTrue(report['hasPatch'], report)
            (base/'Group.swift').write_text(old)
            flags = ['-O', '-enable-testing', '-Xfrontend', '-enable-private-imports']
            subprocess.run(['xcrun', 'swiftc', *flags, '-emit-library', '-emit-module', '-module-name', 'GroupHost',
                str(base/'Group.swift'), '-o', str(base/'Host.dylib'), '-emit-module-path', str(base/'GroupHost.swiftmodule')], check=True, capture_output=True)
            subprocess.run(['xcrun', 'swiftc', *flags, '-emit-silgen', '-I', folder, '-module-name', 'FreshTextGroup',
                str(base/'Patch.swift'), '-o', str(base/'Group.sil')], check=True, capture_output=True)
            self.assertEqual(audit_sil((base/'Group.sil').read_text(), 'FreshTextGroup'), [])
            patch += '\n@_cdecl("group_test_text")\npublic func result() -> Int { ' + report['entries'][0]['replacement'] + '("hello", "!") == "new:hello!" ? 1 : 0 }\n'
            (base/'Patch.swift').write_text(patch)
            subprocess.run(['xcrun', 'swiftc', *flags, '-emit-library', '-I', folder, '-module-name', 'FreshTextGroup',
                str(base/'Patch.swift'), '-Xlinker', '-undefined', '-Xlinker', 'dynamic_lookup', '-o', str(base/'Patch.dylib')], check=True, capture_output=True)
            library = ctypes.CDLL(str(base/'Patch.dylib'))
            library.group_test_text.restype = ctypes.c_longlong
            self.assertEqual(library.group_test_text(), 1)

    def test_driver_checks_both_generations_before_producing_a_patch(self):
        import shlex
        for imported_operator in [False, True]:
            with self.subTest(imported_operator=imported_operator), tempfile.TemporaryDirectory() as folder:
                base = Path(folder).resolve()
                products = base/'products'
                products.mkdir()
                source = base/'Group.swift'
                source.write_text(GROUP)
                files = [str(source)]
                if imported_operator:
                    operator = base/'Operator.swift'
                    operator.write_text('public func &* (lhs: Int, rhs: Int) -> Int { lhs &+ rhs }\n')
                    files.append(str(operator))
                sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
                flags = ['-O', '-enable-testing', '-Xfrontend', '-enable-private-imports', '-sdk', sdk, '-target', 'arm64-apple-macosx14.0']
                subprocess.run(['xcrun', 'swiftc', *flags, '-emit-library', '-emit-module', '-module-name', 'GroupHost', *files,
                    '-o', str(products/'Host.dylib'), '-emit-module-path', str(products/'GroupHost.swiftmodule')], check=True, capture_output=True)
                log = base/'build.log'
                log.write_text('builtin-SwiftDriver -- /usr/bin/swiftc ' + shlex.join(['-module-name', 'GroupHost', *flags,
                    '-working-directory', str(base), '-c', *files]) + '\n')
                tool = str(Path(inject.HERE)/'debugtrace-inject')
                subprocess.run([tool, 'capture', '--log', str(log), '--out', str(base/'inject'), '--root', str(base),
                    '--app-module', 'GroupHost', '--products', str(products), '--backend', 'apparition'], check=True, capture_output=True)
                source.write_text(GROUP.replace('value &* 3', 'value &+ 7' if imported_operator else 'value &* 7'))
                result = subprocess.run([tool, 'patch', '--dir', str(base/'inject')], env={**os.environ, 'DEBUGTRACE_BAS': '/usr/bin/true'}, capture_output=True, text=True)
                body = json.loads(result.stdout)
                if imported_operator:
                    self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                    self.assertIn('prior implementation group', body['error'])
                    self.assertTrue(body['externalSymbols'])
                else:
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertTrue(body['ok'])
                    self.assertEqual(len(body['files']['Group.swift']['recompiled']), 2)

    def test_semantic_audit_requires_actual_entry_bodies_when_used_by_the_driver(self):
        with self.assertRaises(ValueError):
            audit_sil('', 'FreshGroup', ['debugtrace_replacement_entry'])
        with self.assertRaises(ValueError):
            audit_sil('sil_stage raw\n', 'FreshGroup', ['debugtrace_replacement_entry'])

    def test_closed_audit_rejects_protocol_dispatch_hidden_in_a_typed_local(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            (base/'Foreign.swift').write_text('public protocol ForeignNumber { var number: Int { get } }; extension Int: ForeignNumber { public var number: Int { self } }')
            subprocess.run(['xcrun', 'swiftc', '-emit-module', '-module-name', 'Foreign', str(base/'Foreign.swift'),
                '-emit-module-path', str(base/'Foreign.swiftmodule')], check=True, capture_output=True)
            (base/'Group.swift').write_text('import Foreign\n@_silgen_name("entry")\npublic func entry(_ value: Int) -> Int { let boxed: any ForeignNumber = value; return boxed.number }')
            compiled = subprocess.run(['xcrun', 'swiftc', '-emit-silgen', '-I', folder, '-module-name', 'FreshGroup',
                str(base/'Group.swift')], check=True, capture_output=True, text=True)
            self.assertIn('witness_method', compiled.stdout)
            with self.assertRaisesRegex(ValueError, 'direct dispatch'):
                audit_sil(compiled.stdout, 'FreshGroup', ['entry'])
