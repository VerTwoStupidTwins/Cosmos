#define main sampler_entry
#include "sample.c"
#undef main
#include <assert.h>

int main(void) {
    struct counter c = {.a = 30, .t = 100};
    assert(utilization(c, 55, 200) == 25.0);
    assert(utilization(c, 30, 200) == 0);
    assert(utilization(c, 130, 200) == 100);
    assert(utilization(c, 30, 100) < 0);
    assert(utilization(c, 25, 200) < 0);
    assert(utilization(c, 131, 200) < 0);
    return 0;
}
