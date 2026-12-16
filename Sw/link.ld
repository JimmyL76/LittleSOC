/* memory map of the CPU in LittleRISC-V, see memory.sv
   rom is I_MEM at 0x0000, 16 KB. instructions and read-only data live here
   ram is D_MEM at 0x4000, 16 KB. only zero-initialized data lives here
   the stack grows down from 0x8000 (start.s) */
OUTPUT_ARCH( "riscv" )
ENTRY( _start )

MEMORY
{
    rom (rx) : ORIGIN = 0x00000000, LENGTH = 16K
    ram (rw) : ORIGIN = 0x00004000, LENGTH = 16K
}

STACK_BYTES = 0x400;

SECTIONS
{
    /* start.s must be the first object so _start lands at address 0 */
    .text : { *(.text*) . = ALIGN(4); } > rom

    /* constant tables and string literals stay in rom, the cpu reads them
       through port B of I_MEM (see the ROM literal mux in risc_v / complete_risc_v) */
    .rodata : { *(.rodata*) *(.srodata*) . = ALIGN(4); } > rom

    /* nothing copies initialized data from rom to ram, so it must not exist.
       it would also make objcopy pad the binary out to 0x4000 */
    .data : { *(.data*) *(.sdata*) } > ram

    .bss (NOLOAD) :
    {
        __bss_start = .;
        *(.sbss*) *(.bss*) *(COMMON)
        . = ALIGN(4);
        __bss_end = .;
    } > ram

    /DISCARD/ : { *(.comment) *(.eh_frame*) *(.riscv.attributes) *(.note*) }

    ASSERT(SIZEOF(.data) == 0, "initialized .data is not supported: nothing copies it to ram. keep tables const (rodata) and copy them in code")
    ASSERT(__bss_end <= ORIGIN(ram) + LENGTH(ram) - STACK_BYTES, "bss leaves less than 1 KB of stack below 0x8000")
}
