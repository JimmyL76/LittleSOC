// measurement #1: 32x32 int32 GEMM on the LittleRISC-V cpu alone
//
// C = A * B with the plain i-j-k triple loop, the same formulation as the gpu kernel
// and as the reference in gen_gemm_data.py. no tiling, no unrolling by hand, no division
// the inputs come from gemm_data.h and are copied into d_mem before timing starts
//
// timing: a store to the marker register at 0x9108 timestamps the soc cycle it commits
//   marker 0 = start of the triple loop, marker 1 = end of it
//   measurement #1 = marker 1 - marker 0, in soc cycles
// the copy of A and B and the marker stores are outside that interval's work
//
// buffers sit at fixed addresses in d_mem (0x4000 to 0x7FFF), the same offsets the gpu
// uses in its own data memory, so the testbench knows where to read C:
//   A 0x4000   B 0x5000   C 0x6000   stack grows down from 0x8000
#include "gemm_data.h"

#define MARK (*(volatile uint32_t *)0x00009108)
#define D_MEM_BASE 0x00004000u

static int32_t *const A = (int32_t *)(D_MEM_BASE + GPU_A_OFFSET);
static int32_t *const B = (int32_t *)(D_MEM_BASE + GPU_B_OFFSET);
static int32_t *const C = (int32_t *)(D_MEM_BASE + GPU_C_OFFSET);

int main(void) {
    // A_init and B_init live in rom. the cpu reads them through the rom literal path
    for (int i = 0; i < GEMM_N * GEMM_N; i++) {
        A[i] = A_init[i];
        B[i] = B_init[i];
    }

    MARK = 0;
    for (int i = 0; i < GEMM_N; i++) {
        for (int j = 0; j < GEMM_N; j++) {
            int32_t acc = 0;
            for (int k = 0; k < GEMM_N; k++)
                acc += A[i * GEMM_N + k] * B[k * GEMM_N + j];
            C[i * GEMM_N + j] = acc;
        }
    }
    MARK = 1;

    while (1) { }
}
