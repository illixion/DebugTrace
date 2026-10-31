"""Check generated implementation-group SIL before optimization and signing."""
import re
import subprocess


def audit_sil(text, module, expected_entries=None):
    if expected_entries is not None:
        if not re.search(r'^sil_stage raw\s*$', text, re.M):
            raise ValueError('implementation audit did not receive raw SIL')
        definitions = set(re.findall(r'^sil[^\n]*?\s@([^\s:]+)[^\n]*\{\s*$', text, re.M))
        if not set(expected_entries).issubset(definitions):
            raise ValueError('implementation audit is missing an entry body')
    symbols = sorted(set(re.findall(r'\b(?:function_ref|dynamic_function_ref|global_addr|global_value)\s+@([^\s:]+)', text)))
    if not symbols:
        return []
    result = subprocess.run(['xcrun', 'swift-demangle', '--expand'], input='\n'.join(symbols) + '\n', capture_output=True, text=True)
    if result.returncode:
        raise ValueError('could not inspect implementation-group symbol ownership')
    chunks = result.stdout.split('Demangling for ')[1:]
    if len(chunks) != len(symbols):
        raise ValueError('unrecognized demangler output for implementation-group audit')
    rejected = []
    for symbol, chunk in zip(symbols, chunks):
        if chunk.splitlines()[0] != symbol:
            raise ValueError('symbol order changed during implementation-group audit')
        owners = set(re.findall(r'kind=Module, text="([^"\n]+)"', chunk))
        if not owners or owners - {'Swift', module}:
            rejected.append(symbol)
    return rejected
