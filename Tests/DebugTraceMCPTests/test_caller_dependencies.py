"""Observed dependency evidence from real Swift optimizer remarks, never permission to patch."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from test_debugtrace_inject import inject
from caller_dependencies import affected_callers, capture_records, parse_records, caller_closure, stage_records

SOURCE = '''public func helper(_ x: Int) -> Int { x &* 3 &+ 1 }
public func caller(_ x: Int) -> Int { helper(x) &+ 2 }
public func generic<T: FixedWidthInteger>(_ x: T) -> T { x &+ 1 }
public func specialized(_ x: Int) -> Int { generic(x) }
'''


class CallerDependencyTests(unittest.TestCase):
    def test_reads_real_inline_and_specialization_records_and_queries_source_locations(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            source = base/'Probe.swift'
            source.write_text(SOURCE)
            subprocess.run(['xcrun', 'swiftc', '-O', '-emit-library', '-module-name', 'CallerProbe',
                '-save-optimization-record', '-save-optimization-record-path', str(base/'Probe.opt.yaml'),
                str(source), '-o', str(base/'Probe.dylib')], check=True, capture_output=True)
            graph = capture_records(folder, [str(source)])
            self.assertFalse(graph['complete'])
            self.assertEqual(graph['unparsedRelevantRecords'], 0)
            edges = affected_callers(graph, str(source), 1)
            self.assertTrue(any(e['callee'] == 'CallerProbe.helper(_:)' and e['caller'] == 'CallerProbe.caller(_:)' for e in edges), graph)
            self.assertTrue(any(e['kind'] == 'specialized' for e in affected_callers(graph, str(source), 3)), graph)
            self.assertEqual(affected_callers(graph, str(source), 200), [])
            (base/'modules.json').write_text(json.dumps({'root': folder, 'modules': {}, 'callerRecords': {'complete': False}}))
            (base/'callers.json').write_text(json.dumps(graph))
            def query():
                result = subprocess.run([str(Path(inject.HERE)/'debugtrace-inject'), 'callers', '--dir', folder,
                    '--file', 'Probe.swift', '--line', '1'], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                return json.loads(result.stdout)
            self.assertTrue(query()['sourceMatchesBuild'])
            source.write_text(SOURCE.replace('3 &+ 1', '7 &+ 1'))
            result = query()
            self.assertFalse(result['sourceMatchesBuild'])
            self.assertFalse(result['complete'])
            self.assertTrue(result['observedCallers'])
            source.unlink()
            result = query()
            self.assertFalse(result['sourceExists'])
            self.assertFalse(result['sourceMatchesBuild'])

    def test_missing_or_unknown_evidence_cannot_become_a_complete_graph(self):
        text = '''--- !Passed
Pass: sil-inliner
Name: sil.Inlined
Function: '$sMissing'
Args:
  - Unknown: missing
...
'''
        edges, unknown = parse_records(text)
        self.assertEqual(edges, [])
        self.assertEqual(unknown, 1)
        with tempfile.TemporaryDirectory() as folder:
            graph = capture_records(folder, [])
            self.assertEqual(graph['edges'], [])
            self.assertFalse(graph['complete'])

    def test_missed_inlining_is_not_recorded_as_an_inline_dependency(self):
        edges, unknown = parse_records('''--- !Missed
Pass: inline
Name: NoDefinition
Function: '$sCaller'
Args:
  - Callee: helper
  - Caller: caller
...
''')
        self.assertEqual((edges, unknown), ([], 0))

    def test_observed_transitive_closure_handles_cycles_and_missing_caller_locations(self):
        def loc(line): return {'file': '/tmp/Probe.swift', 'line': line, 'column': 1}
        def edge(callee, caller):
            return {'calleeLocation': loc(callee), 'callerLocation': loc(caller) if caller else None,
                    'callerSymbol': 'unresolved' if caller is None else str(caller)}
        graph = {'edges': [edge(1, 2), edge(2, 3), edge(3, 1), edge(2, None)]}
        selected, unresolved = caller_closure(graph, '/tmp/Probe.swift', 1)
        self.assertEqual(len(selected), 4)
        self.assertEqual(unresolved, ['unresolved'])

    def test_collects_only_named_compiler_records_and_keeps_incremental_evidence(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            (base/'Probe.opt.yaml').write_text('compiler record')
            (base/'unrelated.opt.yaml').write_text('user work')
            modules = {'App': {'files': [str(base/'Probe.swift')], 'cwd': folder}}
            destination = base/'build/records'
            origins = stage_records(destination, modules, folder)
            self.assertEqual(len(origins), 1)
            self.assertFalse((base/'Probe.opt.yaml').exists())
            self.assertEqual((base/'unrelated.opt.yaml').read_text(), 'user work')
            self.assertEqual(len(list(destination.glob('*.opt.yaml'))), 1)
            self.assertEqual(stage_records(destination, modules, folder), {})
            self.assertEqual(len(list(destination.glob('*.opt.yaml'))), 1)
