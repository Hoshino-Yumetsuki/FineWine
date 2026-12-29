/* Clang emits FH3, so supply small x64 FH4 frames around a C++ throw. Each
 * frame has one try block and a typed catch. The outer FH3 caller can tell
 * whether the FH4 catch ran or the exception propagated out of the frame. */
.text
.macro frame name, flags, bbt:vararg
.p2align 4
.globl \name
\name:
.seh_proc \name
    .seh_handler __CxxFrameHandler4, @unwind, @except
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    callq throw_int
    ud2
.Lresume\@:
    movl 36(%rsp), %eax
    addq $40, %rsp
    retq
    .seh_handlerdata
    .rva .Ldescriptor\@
.text
.seh_endproc

/* RDX points to the original frame. Return the continuation address. */
.Lcaught\@:
    movl 32(%rdx), %eax
    movl %eax, 36(%rdx)
    leaq .Lresume\@(%rip), %rax
    retq

.section .rdata,"dr"
.Ldescriptor\@:
    .byte \flags
    .ifnb \bbt
    .byte \bbt
    .endif
    .rva .Lunwind, .Ltry\@, .Lip
.Ltry\@:
    .byte 2, 0, 0, 2                /* count 1, states 0..0, catch state 1 */
    .rva .Lhandlers\@
.Lhandlers\@:
    .byte 2, 6                      /* count 1, type and object offset */
    .rva "??_R0H@8"                 /* compiler's type descriptor for int */
    .byte 64                        /* catch by value at offset 32 */
    .rva .Lcaught\@
.text
.endm

.section .rdata,"dr"
.Lunwind:
    .byte 2, 8                      /* state 0 has no cleanup */
.Lip:
    .byte 2, 0, 2                   /* state 0 from function start */
.text
frame fh4_plain,    0x38
frame fh4_bbt,      0x3c, 2
frame fh4_wide,     0x3c, 0x0f, 0x78, 0x56, 0x34, 0x92
frame fh4_reserved, 0xb8
