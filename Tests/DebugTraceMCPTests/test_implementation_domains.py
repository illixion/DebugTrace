"""Compiler-backed incoming-use coverage and multi-file caller invalidation."""
import ctypes
import json
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest

from test_debugtrace_inject import inject
from implementation_domains import incoming_uses

LEAF = '''enum DebugTraceImplementationLeaf {
    @inline(__always)
    static func leaf(_ value: Int) -> Int { value * 3 }
}
'''
CALLER = '''enum DebugTraceImplementationCaller {
    @inline(__always)
    static func caller(_ value: Int) -> Int { DebugTraceImplementationLeaf.leaf(value) + 1 }
}
'''
ENTRIES = '''@_silgen_name("debugtrace_entry_domain_first")
@inline(never)
@_optimize(none)
public func first(_ value: Int, _ offset: Int) -> Int { DebugTraceImplementationCaller.caller(value) + offset }
@_silgen_name("debugtrace_entry_domain_second")
@inline(never)
@_optimize(none)
public func second(_ value: Int, _ offset: Int) -> Int { DebugTraceImplementationCaller.caller(value) + offset + 100 }
'''
OUTSIDE = '''@_silgen_name("debugtrace_entry_outside")
@inline(never)
@_optimize(none)
public func outside(_ value: Int, _ offset: Int) -> Int { value + offset }
public func diagnosticLabel() -> String { "DebugTraceImplementationLeaf" }
'''


class ImplementationDomainTests(unittest.TestCase):
    def capture(self, base, outside=OUTSIDE, client=None, second_domain=False):
        domain = base/'DebugTraceImplementationMath'
        domain.mkdir()
        sources = {'Leaf.swift': LEAF, 'Caller.swift': CALLER, 'Entries.swift': ENTRIES}
        for name, text in sources.items():
            (domain/name).write_text(text)
        (base/'Outside.swift').write_text(outside)
        files = sorted(str(domain/name) for name in sources) + [str(base/'Outside.swift')]
        if second_domain:
            second = base/'DebugTraceImplementationSecond'
            second.mkdir()
            for name, text in sources.items():
                if name == 'Entries.swift':
                    text = text.split('@_silgen_name("debugtrace_entry_domain_second")')[0]
                    text = text.replace('ImplementationCaller', 'ImplementationOtherCaller')
                    text = text.replace('domain_first', 'domain_third').replace('func first(', 'func third(')
                else:
                    text = text.replace('ImplementationLeaf', 'ImplementationOtherLeaf').replace('ImplementationCaller', 'ImplementationOtherCaller')
                    text = text.replace('value * 3', 'value * 5')
                (second/name.replace('.swift', 'Second.swift')).write_text(text)
                files.append(str(second/name.replace('.swift', 'Second.swift')))
        generated = base/'DerivedData'/'DerivedSources'/'Generated.swift'
        generated.parent.mkdir(parents=True)
        generated.write_text('public func generatedInput() -> Int { 1 }\n')
        files.append(str(generated))
        products = base/'products'
        products.mkdir()
        sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
        flags = ['-O', '-enable-testing', '-Xfrontend', '-enable-private-imports', '-sdk', sdk, '-target', 'arm64-apple-macosx14.0']
        result = subprocess.run(['xcrun', 'swiftc', *flags, '-whole-module-optimization', '-emit-library', '-emit-module',
            '-module-name', 'DomainHost', *files, '-o', str(products/'Host.dylib'),
            '-emit-module-path', str(products/'DomainHost.swiftmodule')], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        log = base/'build.log'
        commands = ['builtin-SwiftDriver -- /usr/bin/swiftc ' + shlex.join(['-module-name', 'DomainHost', *flags,
            '-working-directory', str(base), '-c', *files])]
        if client is not None:
            (base/'Client.swift').write_text(client)
            commands.append('builtin-SwiftDriver -- /usr/bin/swiftc ' + shlex.join(['-module-name', 'Client', *flags, '-c', str(base/'Client.swift')]))
        log.write_text('\n'.join(commands) + '\n')
        self.tool = str(Path(inject.HERE)/'debugtrace-inject')
        result = subprocess.run([self.tool, 'capture', '--log', str(log), '--out', str(base/'inject'), '--root', str(base),
            '--app-module', 'DomainHost', '--products', str(products), '--backend', 'apparition'], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return domain

    def patch(self, base, *args):
        result = subprocess.run([self.tool, 'patch', '--dir', str(base/'inject'), *args],
            env={**os.environ, 'DEBUGTRACE_BAS': '/usr/bin/true'}, capture_output=True, text=True)
        try:
            return result, json.loads(result.stdout)
        except ValueError:
            self.fail(result.stdout + result.stderr)

    def test_leaf_only_edit_recompiles_cross_file_callers_and_all_entries(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder).resolve()
            domain = self.capture(base)
            (domain/'Leaf.swift').write_text(LEAF.replace('value * 3', 'value * 7'))
            # An unrelated unselected edit must not enter the coverage candidate.
            (base/'Outside.swift').write_text(OUTSIDE.replace('value + offset', 'DebugTraceImplementationLeaf.leaf(value) + offset'))
            result, body = self.patch(base, '--file', str(domain/'Leaf.swift'))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(set(body['commit']), {str(domain/name) for name in ('Leaf.swift', 'Caller.swift', 'Entries.swift')})
            self.assertEqual(body['domainCoverage']['generations'], ['build', 'live', 'candidate'])
            primary = body['files']['DebugTraceImplementationMath/Caller.swift']
            self.assertEqual(len(primary['entries']), 2)
            self.assertEqual(len(primary['recompiled']), 2)
            library = ctypes.CDLL(body['dylibs'][0]['path'])
            for entry, expected in zip(primary['entries'], (71, 171)):
                function = getattr(library, entry['replacement'])
                function.argtypes = [ctypes.c_longlong, ctypes.c_longlong]
                function.restype = ctypes.c_longlong
                self.assertEqual(function(10, 0), expected)
            # Editor changes after compiling must not rewrite what live/ claims ran.
            (domain/'Leaf.swift').write_text(LEAF.replace('value * 3', 'value * 99'))
            committed = subprocess.run([self.tool, 'commit', '--dir', str(base/'inject'),
                '--record', body['record'], '--sources', body['sourceSnapshots'],
                *sum((['--file', path] for path in body['commit']), [])], capture_output=True, text=True)
            self.assertEqual(committed.returncode, 0, committed.stdout + committed.stderr)
            live_leaf = base/'inject'/'live'/str(domain/'Leaf.swift').lstrip('/')
            self.assertEqual(live_leaf.read_text(), LEAF.replace('value * 3', 'value * 7'))

    def test_original_outside_callers_or_escaping_helpers_cannot_be_hidden_by_source_edits(self):
        for extra in ['public func escaped(_ x: Int) -> Int { DebugTraceImplementationLeaf.leaf(x) }',
                      'public func escape() -> (Int) -> Int { DebugTraceImplementationLeaf.leaf }',
                      'public func metatype() -> Any.Type { DebugTraceImplementationLeaf.self }']:
            with self.subTest(extra=extra), tempfile.TemporaryDirectory() as folder:
                base = Path(folder).resolve()
                domain = self.capture(base, OUTSIDE + extra)
                (domain/'Leaf.swift').write_text(LEAF.replace('value * 3', 'value * 7'))
                (base/'Outside.swift').write_text(OUTSIDE)
                result, body = self.patch(base, '--file', str(domain/'Leaf.swift'))
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('build app module', body['error'])
                self.assertTrue(body['outsideCallers'])

    def test_unrelated_entry_patches_cannot_introduce_an_outside_caller(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder).resolve()
            self.capture(base)
            (base/'Outside.swift').write_text(OUTSIDE.replace('value + offset', 'DebugTraceImplementationLeaf.leaf(value) + offset'))
            result, body = self.patch(base, '--file', str(base/'Outside.swift'))
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn('candidate app module', body['error'])

    def test_original_operator_dependencies_and_external_extensions_are_rejected(self):
        extras = [
            'public func &* (lhs: Int, rhs: Int) -> Int { lhs &+ rhs }',
            'extension DebugTraceImplementationLeaf { static func escaped(_ x: Int) -> Int { leaf(x) } }',
            'typealias Alias = DebugTraceImplementationLeaf\nextension Alias { static func escaped(_ x: Int) -> Int { leaf(x) } }',
        ]
        for extra in extras:
            with self.subTest(extra=extra), tempfile.TemporaryDirectory() as folder:
                base = Path(folder).resolve()
                domain = self.capture(base, OUTSIDE + extra)
                changed_leaf = ('value &* 7' if extra.startswith('public func &*') else 'value + 7')
                (domain/'Leaf.swift').write_text(LEAF.replace('value * 3', changed_leaf))
                result, body = self.patch(base, '--file', str(domain/'Leaf.swift'))
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('domain', body['error'].lower())

    def test_snippets_cannot_bypass_domain_entries_but_can_call_them(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder).resolve()
            self.capture(base)
            result, body = self.patch(base, '--run', 'return DomainHost.DebugTraceImplementationLeaf.leaf(10)')
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn('snippet accesses implementation helpers', body['error'])
            result, body = self.patch(base, '--run', 'return first(10, 0)')
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(body['ok'])

    def test_privileged_client_imports_and_missing_sources_fail_closed(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder).resolve()
            domain = self.capture(base, client='@testable import DomainHost\n')
            (domain/'Leaf.swift').write_text(LEAF.replace('value * 3', 'value * 7'))
            result, body = self.patch(base, '--file', str(domain/'Leaf.swift'))
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn('privileged import', body['error'])
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder).resolve()
            domain = self.capture(base)
            (domain/'Leaf.swift').write_text(LEAF.replace('value * 3', 'value * 7'))
            (base/'inject'/'build'/str(base/'Outside.swift').lstrip('/')).unlink()
            result, body = self.patch(base, '--file', str(domain/'Leaf.swift'))
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn('missing captured source', body['error'])

    def test_coverage_requires_original_raw_bodies(self):
        with self.assertRaises(ValueError):
            incoming_uses('sil_stage canonical\n', 'Host', ['DebugTraceImplementationLeaf'], ['entry'])
        with self.assertRaises(ValueError):
            incoming_uses('sil_stage raw\n', 'Host', ['DebugTraceImplementationLeaf'], ['entry'])

    def test_inactive_scheme_records_do_not_opt_the_active_app_into_domains(self):
        state = {'appModule': 'Active', 'modules': {
            'Active': {'files': ['/App/Source.swift']},
            'Lab': {'files': ['/App/DebugTraceImplementationLab/Leaf.swift']},
        }}
        self.assertEqual(inject.domain_members(state), {})

    def test_multiple_domains_regenerate_as_one_entry_transaction(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder).resolve()
            domain = self.capture(base, second_domain=True)
            (domain/'Leaf.swift').write_text(LEAF.replace('value * 3', 'value * 7'))
            second = base/'DebugTraceImplementationSecond'/'LeafSecond.swift'
            second.write_text(second.read_text().replace('value * 5', 'value * 9'))
            result, body = self.patch(base)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            entries = [entry for report in body['files'].values() for entry in report.get('entries', [])]
            self.assertEqual(len({entry['replacement'] for entry in entries}), 3)
            self.assertEqual(len(body['domainCoverage']['recompiledSources']), 6)

    def test_macro_expansions_and_a_different_compiler_cannot_supply_coverage(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder).resolve()
            domain = self.capture(base, OUTSIDE + '\nimport Observation\n@Observable final class Model { var count = 0 }\n')
            (domain/'Leaf.swift').write_text(LEAF.replace('value * 3', 'value * 7'))
            result, body = self.patch(base, '--file', str(domain/'Leaf.swift'))
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn('macro-generated callers', body['error'])
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder).resolve()
            domain = self.capture(base)
            state_file = base/'inject'/'modules.json'
            state = json.loads(state_file.read_text())
            state['coverageCompiler'] = 'a different toolchain'
            state_file.write_text(json.dumps(state))
            (domain/'Leaf.swift').write_text(LEAF.replace('value * 3', 'value * 7'))
            result, body = self.patch(base, '--file', str(domain/'Leaf.swift'))
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn('captured compiler', body['error'])
