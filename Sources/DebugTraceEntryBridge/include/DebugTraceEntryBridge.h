#pragma once
#include <stdint.h>
int debugtrace_entry_traced(void);
uint64_t debugtrace_entry_commit(const uint64_t *entries, uint64_t count);
