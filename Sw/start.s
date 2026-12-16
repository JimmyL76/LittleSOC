.section .text
.global _start

_start:
    # stack at top of d_mem, which is 0x4000-0x7FFF, so the first push lands at 0x7FFC
    li sp, 0x00008000

    call main

    # if main ever returns, stay here
_park:
    j _park
