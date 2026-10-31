"""Read observed Swift optimizer dependencies. Never authorizes a patch.

This deliberately parses only the scalar fields we need from Swift/LLVM's YAML
remarks, not general YAML. Unknown relevant records are counted, never treated
as evidence that a caller is independent.
"""
import hashlib
import json
import os
from pathlib import Path
import re


def scalar(text):
    text = text.strip()
    if text.startswith("'") and text.endswith("'"):
        return text[1:-1].replace("''", "'")
    if text.startswith('"'):
        return json.loads(text)
    if re.fullmatch(r'[A-Za-z0-9_.$/ :+<>?()=-]+', text):
        return text
    raise ValueError('unsupported optimization-record scalar')


def location(text):
    match = re.search(r"DebugLoc:\s*\{\s*File:\s*('(?:[^']|'')*'|\"(?:[^\"\\]|\\.)*\"|[^,{}]+),\s*Line:\s*(\d+),\s*Column:\s*(\d+)\s*\}", text)
    if not match:
        return None
    return {'file': scalar(match[1]), 'line': int(match[2]), 'column': int(match[3])}


def argument(document, key):
    match = re.search(r'^  - ' + re.escape(key) + r':\s*(.*?)\s*$', document, re.M)
    if not match:
        return None
    end = document.find('\n  - ', match.end())
    return scalar(match[1]).strip('"'), location(document[match.end():end if end != -1 else len(document)])


def parse_records(text):
    edges, unknown = [], 0
    for document in re.split(r'^--- ', text, flags=re.M)[1:]:
        name = re.search(r'^Name:\s*(\S+)\s*$', document, re.M)
        if not name or name[1] not in ('sil.Inlined', 'sil.Specialized', 'Inlined'):
            continue
        if not document.startswith('!Passed\n'):
            continue
        try:
            symbol = re.search(r'^Function:\s*(.*?)\s*$', document, re.M)
            callee = argument(document, 'Callee' if name[1] != 'sil.Specialized' else 'Function')
            caller = argument(document, 'Caller')
            if symbol is None or callee is None:
                raise ValueError('missing function')
            edges.append({'kind': 'specialized' if name[1] == 'sil.Specialized' else 'inlined',
                'callerSymbol': scalar(symbol[1]), 'caller': caller[0] if caller else None,
                'callerLocation': caller[1] if caller else None, 'callSite': location(document.split('Args:', 1)[0]),
                'callee': callee[0], 'calleeLocation': callee[1]})
        except (ValueError, TypeError):
            unknown += 1
    return edges, unknown


def capture_records(directory, sources):
    edges, records, unknown = [], [], 0
    for path in sorted(Path(directory).rglob('*.opt.yaml')):
        raw = path.read_bytes()
        parsed, missed = parse_records(raw.decode('utf-8'))
        edges.extend(parsed)
        unknown += missed
        records.append({'path': str(path), 'sha256': hashlib.sha256(raw).hexdigest()})
    fingerprints = {}
    for path in sources:
        if os.path.isfile(path):
            fingerprints[os.path.realpath(path)] = hashlib.sha256(Path(path).read_bytes()).hexdigest()
    return {'schema': 'debugtrace-observed-callers/1', 'complete': False,
            'limitation': 'Optimization remarks are observed dependencies, not a complete invalidation graph. Absence of an edge does not authorize patching. Retained incremental records can over-report old dependencies.',
            'records': records, 'unparsedRelevantRecords': unknown, 'sourceSHA256': fingerprints, 'edges': edges}


def affected_callers(graph, file, line=None):
    """Direct observed callers of declarations in a source file (optionally one line)."""
    file = os.path.realpath(file)
    result = []
    for edge in graph['edges']:
        loc = edge.get('calleeLocation') or {}
        if os.path.realpath(loc.get('file', '')) == file and (line is None or loc.get('line') == line):
            result.append(edge)
    return result


def caller_closure(graph, file, line=None):
    """Follow only observed declaration-location edges; report unresolved continuations."""
    pending = [(os.path.realpath(file), line, None)]
    visited, selected, unresolved = set(), {}, set()
    while pending:
        file, line, column = pending.pop()
        if (file, line, column) in visited:
            continue
        visited.add((file, line, column))
        for edge in affected_callers(graph, file, line):
            if column is not None and (edge.get('calleeLocation') or {}).get('column') != column:
                continue
            selected[json.dumps(edge, sort_keys=True)] = edge
            caller = edge.get('callerLocation')
            if caller:
                pending.append((os.path.realpath(caller['file']), caller['line'], caller['column']))
            else:
                unresolved.add(edge['callerSymbol'])
    return list(selected.values()), sorted(unresolved)


def stage_records(destination, modules, root):
    """Collect named compiler outputs, preserving incremental records from earlier builds.

    Xcode's integrated driver defaults some outputs to the module working directory.
    Only paths implied by captured compiler inputs are collected, never arbitrary YAML.
    """
    destination = Path(destination)
    destination.mkdir(parents=True, exist_ok=True)
    origins = {}
    for module, record in modules.items():
        names = {module + '.opt.yaml'} | {Path(f).stem + '.opt.yaml' for f in record['files']}
        for directory in {root, record.get('cwd') or root}:
            for name in names:
                source = Path(directory) / name
                if not source.is_file() or source.is_symlink():
                    continue
                tag = hashlib.sha256(str(source.resolve()).encode()).hexdigest()[:16]
                target = destination / (tag + '-' + name)
                source.replace(target)
                origins[str(target)] = str(source)
    return origins
