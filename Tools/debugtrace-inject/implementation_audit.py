"""Check generated implementation-group SIL before optimization and signing."""
import re
import subprocess


def audit_sil(text, module, expected_entries=None, direct_only=False):
    if expected_entries is not None:
        if not re.search(r'^sil_stage raw\s*$', text, re.M):
            raise ValueError('implementation audit did not receive raw SIL')
        definitions = set(re.findall(r'^sil[^\n]*?\s@([^\s:]+)[^\n]*\{\s*$', text, re.M))
        if not set(expected_entries).issubset(definitions):
            raise ValueError('implementation audit is missing an entry body')
    if expected_entries is not None or direct_only:
        # Witness/key-path dispatch can execute an external getter or callback
        # without a function_ref naming it. Ownership of direct refs is not enough.
        dynamic_dispatch = r'(?:class_method|super_method|objc_method|objc_super_method|keypath|(?:init|open)_existential_[a-z_]+)'
        if re.search(r'^\s*(?:%[^\n=]+\s*=\s*)?(?:' + dynamic_dispatch + r')\b', text, re.M):
            raise ValueError('implementation groups require direct dispatch; existential, dynamic and key-path operations are unsupported')
        # Existing single-file groups retain their scalar witness support for
        # compiler-lowered operations. Domains need a cross-file closed graph,
        # so they require every operation to lower to direct calls.
        if direct_only and re.search(r'^\s*(?:%[^\n=]+\s*=\s*)?witness_method\b', text, re.M):
            raise ValueError('implementation domains require direct lowered calls; protocol-witness dispatch is unsupported')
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
