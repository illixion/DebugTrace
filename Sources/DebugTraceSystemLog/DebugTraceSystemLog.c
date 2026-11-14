#include "DebugTraceSystemLog.h"
#include <dlfcn.h>
#include <os/lock.h>
#include <os/log.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>


#if !DEBUGTRACE_DEVELOPMENT_BUILD

// A build for distribution: no hook, and no private symbol name in the
// binary. Every read falls back to OSLogStore (and release builds refuse the
// system log anyway).
bool dt_syslog_compiled_in(void) { return false; }
bool dt_syslog_start(size_t capacity, size_t byte_capacity) { (void)capacity; (void)byte_capacity; return false; }
bool dt_syslog_capturing(void) { return false; }
void dt_syslog_stop(void) {}
void dt_syslog_set_limits(size_t capacity, size_t byte_capacity) { (void)capacity; (void)byte_capacity; }
void dt_syslog_get_stats(dt_syslog_stats *stats) { memset(stats, 0, sizeof(*stats)); }
size_t dt_syslog_snapshot(const dt_syslog_record ***out, dt_syslog_stats *stats) {
    if (stats) memset(stats, 0, sizeof(*stats));
    *out = NULL;
    return 0;
}
void dt_syslog_release(const dt_syslog_record **records, size_t count) { (void)count; free(records); }
char *dt_syslog_format(const dt_syslog_record *record) { (void)record; return NULL; }

#else

bool dt_syslog_compiled_in(void) { return true; }

// The message libsystem_trace hands a hook. Private, so only the fields read
// here are named, at the offsets measured on macOS 27 / iOS 27; the probe in
// dt_syslog_start checks them before anything is kept.
typedef struct {
    uint64_t words[11];
    const char *format;
    const uint8_t *buffer;
    size_t buffer_size;
    const uint8_t *private_data;
    size_t private_size;
    const char *subsystem;
    const char *category;
    uint64_t tail[8];       // room for fields this does not use
} dt_os_log_message;

typedef void (^dt_hook)(os_log_type_t type, dt_os_log_message *message);
typedef dt_hook (*dt_set_hook_fn)(os_log_type_t level, dt_hook hook);
typedef char *(*dt_copy_string_fn)(dt_os_log_message *message);

typedef struct {
    _Atomic uint32_t references;
    size_t size;
    dt_syslog_record record;
} dt_holder;

#define DT_MAX_BUFFER 8192

static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static dt_holder **ring;
static size_t capacity, byte_capacity, head, count, bytes;
static uint64_t sequence, evicted, dropped;
static _Atomic bool capturing;
static dt_hook previous;
static dt_copy_string_fn copy_string;
static _Thread_local bool inside;

// The probe: a message logged through _os_log_impl with a known format and
// buffer, so the hook can compare pointers rather than read through them.
static const char probe_format[] = "debugtrace hook probe %d";
static uint8_t probe_buffer[8];
static const char probe_subsystem[] = "com.illixion.debugtrace.hook";
static _Atomic int probe_result; // 0 not seen, 1 layout matches, -1 mismatch
static _Thread_local bool probing;

static dt_holder *holder_of(const dt_syslog_record *record) {
    return (dt_holder *)((char *)record - offsetof(dt_holder, record));
}

static void release_holder(dt_holder *holder) {
    if (atomic_fetch_sub_explicit(&holder->references, 1, memory_order_acq_rel) == 1) free(holder);
}

// Under the lock.
static void evict_to_fit(size_t incoming) {
    while (count > 0 && (count >= capacity || bytes + incoming > byte_capacity)) {
        size_t oldest = (head + capacity - count) % capacity;
        dt_holder *holder = ring[oldest];
        ring[oldest] = NULL;
        bytes -= holder->size;
        count--;
        evicted++;
        release_holder(holder);
    }
}

static void keep(os_log_type_t type, const dt_os_log_message *message) {
    size_t buffer_size = message->buffer_size;
    if (!message->format || (buffer_size && !message->buffer) || buffer_size > DT_MAX_BUFFER) {
        os_unfair_lock_lock(&lock); dropped++; os_unfair_lock_unlock(&lock);
        return;
    }
    const char *subsystem = message->subsystem ? message->subsystem : "";
    const char *category = message->category ? message->category : "";
    size_t format_length = strlen(message->format) + 1;
    size_t subsystem_length = strlen(subsystem) + 1;
    size_t category_length = strlen(category) + 1;
    size_t size = sizeof(dt_holder) + buffer_size + format_length + subsystem_length + category_length;
    dt_holder *holder = malloc(size);
    if (!holder) return;
    char *tail = (char *)(holder + 1);
    memcpy(tail, message->buffer, buffer_size);
    holder->record.buffer = (const uint8_t *)tail; tail += buffer_size;
    memcpy(tail, message->format, format_length);
    holder->record.format = tail; tail += format_length;
    memcpy(tail, subsystem, subsystem_length);
    holder->record.subsystem = tail; tail += subsystem_length;
    memcpy(tail, category, category_length);
    holder->record.category = tail;
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    holder->record.seconds = now.tv_sec;
    holder->record.nanoseconds = (int32_t)now.tv_nsec;
    holder->record.type = (uint8_t)type;
    holder->record.buffer_size = (uint32_t)buffer_size;
    atomic_init(&holder->references, 1);
    holder->size = size;

    os_unfair_lock_lock(&lock);
    if (size > byte_capacity) {
        dropped++;
        os_unfair_lock_unlock(&lock);
        free(holder);
        return;
    }
    evict_to_fit(size);
    holder->record.sequence = ++sequence;
    ring[head] = holder;
    head = (head + 1) % capacity;
    count++;
    bytes += size;
    os_unfair_lock_unlock(&lock);
}

static void check_probe(const dt_os_log_message *message) {
    bool matches = message->format == probe_format
        && message->buffer_size == sizeof(probe_buffer)
        && message->subsystem && strcmp(message->subsystem, probe_subsystem) == 0
        && message->category && strcmp(message->category, "probe") == 0;
    if (matches && copy_string) {
        char *text = copy_string((dt_os_log_message *)message);
        matches = text && strcmp(text, "debugtrace hook probe 12345") == 0;
        free(text);
    }
    atomic_store(&probe_result, matches ? 1 : -1);
}

static void on_message(os_log_type_t type, dt_os_log_message *message) {
    if (!inside) {
        inside = true;
        if (probing) {
            check_probe(message);
        } else if (atomic_load_explicit(&capturing, memory_order_relaxed)) {
            keep(type, message);
        }
        inside = false;
    }
    if (previous) previous(type, message);
}

bool dt_syslog_capturing(void) { return atomic_load(&capturing); }

bool dt_syslog_start(size_t requested_capacity, size_t requested_bytes) {
    static os_unfair_lock start_lock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&start_lock);
    static bool attempted, layout_ok;
    if (attempted) {
        if (layout_ok) atomic_store(&capturing, true);
        os_unfair_lock_unlock(&start_lock);
        return layout_ok;
    }
    attempted = true;
    dt_set_hook_fn set_hook = (dt_set_hook_fn)dlsym(RTLD_DEFAULT, "os_log_set_hook");
    copy_string = (dt_copy_string_fn)dlsym(RTLD_DEFAULT, "os_log_copy_message_string");
    if (!set_hook || !copy_string || requested_capacity == 0) {
        os_unfair_lock_unlock(&start_lock);
        return false;
    }
    capacity = requested_capacity;
    byte_capacity = requested_bytes;
    ring = calloc(capacity, sizeof(dt_holder *));
    if (!ring) {
        os_unfair_lock_unlock(&start_lock);
        return false;
    }
    previous = set_hook(OS_LOG_TYPE_INFO, ^(os_log_type_t type, dt_os_log_message *message) {
        on_message(type, message);
    });

    // %d as clang encodes it: summary 0, one argument, scalar descriptor, 4 bytes.
    int32_t value = 12345;
    probe_buffer[0] = 0; probe_buffer[1] = 1; probe_buffer[2] = 0; probe_buffer[3] = 4;
    memcpy(probe_buffer + 4, &value, 4);
    os_log_t probe_log = os_log_create(probe_subsystem, "probe");
    probing = true;
    _os_log_impl((void *)&__dso_handle, probe_log, OS_LOG_TYPE_DEFAULT, probe_format, probe_buffer, sizeof(probe_buffer));
    probing = false;
    bool ok = atomic_load(&probe_result) == 1;
    layout_ok = ok;
    // On a mismatch the hook stays installed (removing it could drop one a
    // tool installed meanwhile) but keeps nothing: it only forwards.
    atomic_store(&capturing, ok);
    os_unfair_lock_unlock(&start_lock);
    return ok;
}

void dt_syslog_stop(void) {
    atomic_store(&capturing, false);
    os_unfair_lock_lock(&lock);
    for (size_t i = 0; i < count; i++) release_holder(ring[(head + capacity - count + i) % capacity]);
    if (ring) memset(ring, 0, capacity * sizeof(dt_holder *));
    head = 0; count = 0; bytes = 0;
    os_unfair_lock_unlock(&lock);
}

void dt_syslog_set_limits(size_t new_capacity, size_t new_bytes) {
    if (new_capacity == 0) return;
    os_unfair_lock_lock(&lock);
    dt_holder **resized = ring ? calloc(new_capacity, sizeof(dt_holder *)) : NULL;
    if (ring && !resized) {
        os_unfair_lock_unlock(&lock);
        return;
    }
    // Keep the newest records that fit the new caps, oldest first.
    size_t kept = 0, kept_bytes = 0, first = count;
    while (first > 0) {
        dt_holder *holder = ring[(head + capacity - count + first - 1) % capacity];
        if (kept + 1 > new_capacity || kept_bytes + holder->size > new_bytes) break;
        kept++;
        kept_bytes += holder->size;
        first--;
    }
    for (size_t i = 0; i < count; i++) {
        dt_holder *holder = ring[(head + capacity - count + i) % capacity];
        if (i < first) {
            evicted++;
            release_holder(holder);
        } else {
            resized[i - first] = holder;
        }
    }
    if (ring) {
        free(ring);
        ring = resized;
        head = kept % new_capacity;
        count = kept;
        bytes = kept_bytes;
    }
    capacity = new_capacity;
    byte_capacity = new_bytes;
    os_unfair_lock_unlock(&lock);
}

// Under the lock.
static void fill_stats(dt_syslog_stats *stats) {
    stats->count = count;
    stats->bytes = bytes;
    stats->capacity = capacity;
    stats->byte_capacity = byte_capacity;
    stats->evicted = evicted;
    stats->dropped = dropped;
}

void dt_syslog_get_stats(dt_syslog_stats *stats) {
    os_unfair_lock_lock(&lock);
    fill_stats(stats);
    os_unfair_lock_unlock(&lock);
}

size_t dt_syslog_snapshot(const dt_syslog_record ***out, dt_syslog_stats *stats) {
    os_unfair_lock_lock(&lock);
    size_t n = count;
    const dt_syslog_record **records = n ? malloc(n * sizeof(*records)) : NULL;
    if (n && !records) n = 0;
    for (size_t i = 0; i < n; i++) {
        dt_holder *holder = ring[(head + capacity - count + i) % capacity];
        atomic_fetch_add_explicit(&holder->references, 1, memory_order_relaxed);
        records[i] = &holder->record;
    }
    if (stats) fill_stats(stats);
    os_unfair_lock_unlock(&lock);
    *out = records;
    return n;
}

void dt_syslog_release(const dt_syslog_record **records, size_t n) {
    for (size_t i = 0; i < n; i++) release_holder(holder_of(records[i]));
    free(records);
}

char *dt_syslog_format(const dt_syslog_record *record) {
    if (!copy_string) return NULL;
    // Only the format and the argument buffer: the private-data part was
    // never kept, so private arguments come out as <private>.
    dt_os_log_message message;
    memset(&message, 0, sizeof(message));
    message.format = record->format;
    message.buffer = record->buffer;
    message.buffer_size = record->buffer_size;
    message.subsystem = record->subsystem;
    message.category = record->category;
    return copy_string(&message);
}

#endif
