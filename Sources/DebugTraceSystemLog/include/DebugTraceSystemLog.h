#ifndef DEBUGTRACE_SYSTEM_LOG_H
#define DEBUGTRACE_SYSTEM_LOG_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// One unified-log message of this process, as it was logged: the format
/// string and the argument buffer, not yet formatted. Immutable once
/// captured; the strings and the buffer live in the same allocation.
typedef struct {
    uint64_t sequence;
    int64_t seconds;        // wall clock when captured
    int32_t nanoseconds;
    uint8_t type;           // os_log_type_t: 0 default, 1 info, 2 debug, 16 error, 17 fault
    uint32_t buffer_size;
    const char *subsystem;  // "" when the message went to OS_LOG_DEFAULT
    const char *category;
    const char *format;
    const uint8_t *buffer;
} dt_syslog_record;

typedef struct {
    size_t count;
    size_t bytes;
    size_t capacity;
    size_t byte_capacity;
    uint64_t evicted;
    uint64_t dropped;       // too large to keep
} dt_syslog_stats;

/// Whether this build carries the hook: development builds only (see
/// Package.swift). Without it every other call is a no-op.
bool dt_syslog_compiled_in(void);

/// Installs the hook (libsystem_trace's private `os_log_set_hook`) and
/// starts keeping messages at info level and above, from now on. Checks the
/// hook's message layout with a probe message first and stays off if it is
/// not the one this was written against. Idempotent; true when capturing.
bool dt_syslog_start(size_t capacity, size_t byte_capacity);
bool dt_syslog_capturing(void);

/// Stops keeping messages and frees what is held. The hook stays installed
/// and only forwards; `dt_syslog_start` resumes.
void dt_syslog_stop(void);

/// Changes the caps, evicting the oldest records to fit. For tests.
void dt_syslog_set_limits(size_t capacity, size_t byte_capacity);

/// The records held now, oldest first, each retained: `*out` is a malloc'd
/// array the caller hands to `dt_syslog_release`. Copies pointers only.
size_t dt_syslog_snapshot(const dt_syslog_record ***out, dt_syslog_stats *stats);
void dt_syslog_release(const dt_syslog_record **records, size_t count);
void dt_syslog_get_stats(dt_syslog_stats *stats);

/// The message text, formatted now, with private arguments as `<private>`.
/// malloc'd; the caller frees it. NULL if libsystem_trace can't format it.
char *dt_syslog_format(const dt_syslog_record *record);

#endif
