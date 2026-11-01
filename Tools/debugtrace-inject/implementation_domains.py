"""Explicit multi-file domains and a fail-closed audit of incoming raw-SIL uses."""
import os
import re
import subprocess
from implementation_audit import audit_sil


def domain_directory(path):
    directory = os.path.dirname(path)
    name = os.path.basename(directory)
    return directory if re.fullmatch(r'DebugTraceImplementation[A-Za-z0-9_]+', name) else None


def incoming_uses(text, module, namespaces, entries, require_definitions=True, declarations=None):
    """Every original-module body outside this domain must be independent of it.

    This examines raw SIL for the complete module, before inlining. It neither
    follows optimizer remarks nor claims a general optimized dependency graph.
    """
    if not namespaces or not re.search(r'^sil_stage raw\s*$', text, re.M):
        raise ValueError('domain coverage requires namespaces and whole-module raw SIL')
    functions = re.findall(r'^(sil[^\n]*?\s@([^\s:]+)[^\n]*\{\n)(.*?)^}[^\n]*$', text, re.M | re.S)
    if len(functions) != len(re.findall(r'^sil\s[^\n]*\{\s*$', text, re.M)) or re.search(r'^\{\s*$', text, re.M):
        raise ValueError('unrecognized raw SIL function-body format')
    definitions = {symbol for _, symbol, _ in functions}
    if not set(entries).issubset(definitions):
        raise ValueError('domain coverage is missing an original entry body')
    references = set(re.findall(r'\b(?:function_ref|dynamic_function_ref)\s+@([^\s:]+)', text))
    symbols = sorted(definitions | references)
    result = subprocess.run(['xcrun', 'swift-demangle', '--compact'], input='\n'.join(symbols) + '\n', capture_output=True, text=True)
    demangled = result.stdout.splitlines()
    if result.returncode or len(demangled) != len(symbols):
        raise ValueError('could not identify domain symbol owners')
    helper_pattern = re.compile(r'^(?:(?:implicit )?closure #\d+ in )*(?:static )?' + re.escape(module) + r'\.(?:' + '|'.join(map(re.escape, namespaces)) + r')\.')
    named_type = re.compile(r'\b(?:' + '|'.join(map(re.escape, namespaces)) + r')\b')
    helpers = {symbol for symbol, name in zip(symbols, demangled)
               if (helper_pattern.search(name) if require_definitions else named_type.search(name))}
    if require_definitions and (not helpers or not helpers.issubset(definitions)):
        raise ValueError('domain coverage is missing an original helper body')
    if declarations is not None:
        isolated_symbols = sorted(set(re.findall(r'^sil[^\n]*?\s@([^\s:]+)[^\n]*\{\s*$', declarations, re.M)))
        isolated = subprocess.run(['xcrun', 'swift-demangle', '--compact'], input='\n'.join(isolated_symbols) + '\n', capture_output=True, text=True)
        isolated_names = isolated.stdout.splitlines()
        if isolated.returncode or len(isolated_names) != len(isolated_symbols):
            raise ValueError('could not identify declared domain helpers')
        def canonical(name):
            return re.sub(r'\(([^()]+) in _[A-Za-z0-9]+\)', r'\1', name)
        actual = {canonical(name) for symbol, name in zip(symbols, demangled) if symbol in helpers}
        expected = {canonical(name) for name in isolated_names if helper_pattern.search(name)}
        if not expected or actual != expected:
            raise ValueError('domain helpers have declarations outside their captured domain sources')
    rejected = []
    for header, symbol, body in functions:
        if (require_definitions and symbol in helpers) or symbol in entries:
            external = set(audit_sil(body, 'Swift', direct_only=True)) - helpers
            if external:
                rejected.append({'caller': symbol, 'externalSymbols': sorted(external)})
            continue
        used = sorted(set(re.findall(r'\b(?:function_ref|dynamic_function_ref)\s+@([^\s:]+)', body)) & helpers)
        # A literal diagnostic string or a SIL comment is not a typed use.
        instructions = re.sub(r'"(?:\\.|[^"\\])*"|//[^\n]*', '', header + body)
        if used or named_type.search(instructions):
            rejected.append({'caller': symbol, 'helpers': used})
    if require_definitions:
        for line in text.splitlines():
            if line.startswith(('sil_witness_table ', 'sil_vtable ', 'sil_global ')) and named_type.search(line):
                rejected.append({'caller': 'external metadata or global declaration', 'helpers': []})
    return rejected
