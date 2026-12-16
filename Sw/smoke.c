// build self-test for the Sw toolchain, not a benchmark
// make TARGET=smoke must produce exactly one mul, read one rodata table from rom,
// and pass check_dump.sh. the volatile operands stop gcc from folding the multiply
#define LEDS (*(volatile int *)0x00008000)

static const int table[4] = {3, -5, 7, -11};

int main(void) {
    volatile int a = 7;
    volatile int b = -6;
    LEDS = a * b + table[a & 3];
    while (1) { }
}
