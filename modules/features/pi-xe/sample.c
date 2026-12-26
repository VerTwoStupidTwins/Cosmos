// One on-demand Xe sample. No arguments, request data, environment settings or process lists.
#define _GNU_SOURCE
#include <drm/xe_drm.h>
#include <fcntl.h>
#include <glob.h>
#include <linux/perf_event.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#define MAX_ENGINES 64

static long long number(const char *dir, const char *name) {
    char path[512];
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    long long value;
    int ok = fscanf(f, "%lli", &value);
    fclose(f);
    return ok == 1 ? value : -1;
}

static int matches(const char *dir, const char *name, const char *expected) {
    char path[512], line[80];
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    int ok = fgets(line, sizeof(line), f) != NULL;
    fclose(f);
    if (!ok) return 0;
    line[strcspn(line, "\n")] = 0;
    return !strcmp(line, expected);
}

// Use the kernel header's two-pass query and bounds-check its flexible array.
static void *query(int fd, unsigned id, size_t header, size_t stride) {
    struct drm_xe_device_query q = {.query = id};
    if (ioctl(fd, DRM_IOCTL_XE_DEVICE_QUERY, &q) || q.size < header || q.size > 65536) return NULL;
    size_t size = q.size;
    void *buf = calloc(1, size);
    if (!buf) return NULL;
    q.data = (uintptr_t)buf;
    if (ioctl(fd, DRM_IOCTL_XE_DEVICE_QUERY, &q) || q.size != size ||
        *(uint32_t *)buf > (size - header) / stride) {
        free(buf);
        return NULL;
    }
    return buf;
}

static void memory(int fd) {
    struct drm_xe_query_mem_regions *m = query(fd, DRM_XE_DEVICE_QUERY_MEM_REGIONS,
        sizeof(*m), sizeof(*m->mem_regions));
    if (!m) return;
    uint64_t total = 0, used = 0;
    for (unsigned i = 0; i < m->num_mem_regions; i++) {
        struct drm_xe_mem_region r = m->mem_regions[i];
        if (r.mem_class == DRM_XE_MEM_REGION_CLASS_VRAM) {
            total += r.total_size;
            used += r.used;
        }
    }
    if (total && used <= total)
        printf(" total_mib=%llu used_mib=%llu", (unsigned long long)(total >> 20),
               (unsigned long long)(used >> 20));
    free(m);
}

struct counter {
    int active, total;
    unsigned class;
    uint64_t a, t;
};

static int event(unsigned type, int cpu, uint64_t config) {
    struct perf_event_attr attr = {.type = type, .size = sizeof(attr), .config = config};
    return syscall(SYS_perf_event_open, &attr, -1, cpu, -1, PERF_FLAG_FD_CLOEXEC);
}

static int read_count(int fd, uint64_t *out) {
    return read(fd, out, sizeof(*out)) == sizeof(*out);
}

static int counters(int fd, const char *pmu, struct counter *out) {
    long long type = number(pmu, "type"), cpu = number(pmu, "cpumask");
    // Reject an unfamiliar event layout instead of silently reading the wrong counters.
    if (type <= 0 || cpu < 0 ||
        !matches(pmu, "format/gt", "config:60-63") ||
        !matches(pmu, "format/engine_class", "config:20-27") ||
        !matches(pmu, "format/engine_instance", "config:12-19") ||
        !matches(pmu, "events/engine-active-ticks", "event=0x02") ||
        !matches(pmu, "events/engine-total-ticks", "event=0x03")) return 0;
    struct drm_xe_query_engines *list = query(fd, DRM_XE_DEVICE_QUERY_ENGINES,
        sizeof(*list), sizeof(*list->engines));
    if (!list) return 0;
    int n = 0;
    for (unsigned i = 0; i < list->num_engines && n < MAX_ENGINES; i++) {
        struct drm_xe_engine_class_instance e = list->engines[i].instance;
        if (e.engine_class > DRM_XE_ENGINE_CLASS_COMPUTE || e.gt_id > 15 || e.engine_instance > 255) continue;
        uint64_t config = ((uint64_t)e.gt_id << 60) | ((uint64_t)e.engine_class << 20)
                          | ((uint64_t)e.engine_instance << 12);
        struct counter c = {.class = e.engine_class, .active = event(type, cpu, config | 2),
                            .total = event(type, cpu, config | 3)};
        if (c.active >= 0 && c.total >= 0 && read_count(c.active, &c.a) && read_count(c.total, &c.t))
            out[n++] = c;
        else {
            if (c.active >= 0) close(c.active);
            if (c.total >= 0) close(c.total);
        }
    }
    free(list);
    return n;
}

static double seconds(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static double utilization(struct counter c, uint64_t active, uint64_t total) {
    if (active < c.a || total <= c.t || active - c.a > total - c.t) return -1;
    return 100.0 * (active - c.a) / (total - c.t);
}

static void sample(int fd, const char *pmu, const char *hwmon, unsigned id) {
    struct counter rows[MAX_ENGINES];
    int n = counters(fd, pmu, rows);
    int card = hwmon && matches(hwmon, "energy1_label", "card");
    long long initial = card ? number(hwmon, "energy1_input") : -1;
    double start = seconds();
    sleep(1);
    double elapsed = seconds() - start;
    long long end = card ? number(hwmon, "energy1_input") : -1;
    const char *names[] = {"render", "copy", "video", "video_enhance", "compute"};
    double peak[] = {-1, -1, -1, -1, -1};
    int valid = 0;
    for (int i = 0; i < n; i++) {
        struct counter c = rows[i];
        uint64_t a, t;
        if (read_count(c.active, &a) && read_count(c.total, &t)) {
            double percent = utilization(c, a, t);
            if (percent >= 0) valid++;
            if (peak[c.class] < percent) peak[c.class] = percent;
        }
        close(c.active);
        close(c.total);
    }
    printf("xe %04x interval_ms=%.0f engines_opened=%d engines_sampled=%d", id, elapsed * 1000, n, valid);
    for (int i = 0; i < 5; i++)
        if (peak[i] >= 0) printf(" %s_max_percent=%.2f", names[i], peak[i]);
    if (initial >= 0 && end >= initial && elapsed > 0)
        printf(" power_w=%.2f", (end - initial) / 1e6 / elapsed);
    memory(fd);
    for (int i = 1; hwmon && i <= 32; i++) {
        char label[32], input[32];
        snprintf(label, sizeof(label), "temp%d_label", i);
        snprintf(input, sizeof(input), "temp%d_input", i);
        const char *key = matches(hwmon, label, "pkg") ? "package_c" :
                          matches(hwmon, label, "vram") ? "vram_c" : NULL;
        if (key) {
            long long value = number(hwmon, input);
            if (value >= 0) printf(" %s=%.1f", key, value / 1000.0);
        }
    }
    puts("");
}

int main(void) {
    // Only the two discrete Arc devices deployed in Cosmos.
    for (int i = 128; i < 144; i++) {
        char device[128], node[64], pmu[128], pattern[192];
        snprintf(device, sizeof(device), "/sys/class/drm/renderD%d/device", i);
        if (number(device, "vendor") != 0x8086) continue;
        long long id = number(device, "device");
        if (id != 0xe212 && id != 0xe20b) continue;
        char *path = realpath(device, NULL);
        if (!path) continue;
        char *bus = strrchr(path, '/') + 1;
        for (char *p = bus; *p; p++) if (*p == ':') *p = '_';
        snprintf(pmu, sizeof(pmu), "/sys/bus/event_source/devices/xe_%s", bus);
        free(path);
        snprintf(node, sizeof(node), "/dev/dri/renderD%d", i);
        int fd = open(node, O_RDONLY | O_CLOEXEC);
        snprintf(pattern, sizeof(pattern), "%s/hwmon/hwmon*", device);
        glob_t hw = {0};
        int found = glob(pattern, 0, NULL, &hw) == 0;
        sample(fd, pmu, found ? hw.gl_pathv[0] : NULL, id);
        globfree(&hw);
        if (fd >= 0) close(fd);
    }
    return 0;
}
