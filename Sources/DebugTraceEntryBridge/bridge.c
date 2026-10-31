#include "DebugTraceEntryBridge.h"
#include <sys/types.h>
#include <sys/sysctl.h>
#include <unistd.h>

int debugtrace_entry_traced(void) {
    struct kinfo_proc info = {0};
    size_t length = sizeof(info);
    int name[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    return sysctl(name, 4, &info, &length, 0, 0) == 0 && (info.kp_proc.p_flag & P_TRACED) != 0;
}
#if defined(__arm64__) && !defined(__arm64e__)
__asm__(".text\n.p2align 2\n.globl _debugtrace_entry_commit\n"
        "_debugtrace_entry_commit:\nmov x16, #0x4151\nbrk #0xf00d\nret\n");
#else
uint64_t debugtrace_entry_commit(const uint64_t *entries, uint64_t count) { return 1; }
#endif
