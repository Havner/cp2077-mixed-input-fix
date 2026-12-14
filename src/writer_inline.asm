; MixedInputFix - inlined device writer support (game 2.51+)
;
; Since 2.51 the hint device writer is no longer a function: the compiler
; inlined it into its only caller, the device poller. The plugin hooks the
; inlined block instead (see InlineWriter in main.cpp and RE-notes.md, "2.51
; port"). The block starts by loading the InkSystem singleton and ends with a
; jump/fall-through to a single exit in the poller. Two Detours hooks:
;
;   block entry -> MIF_InlineWriterEntry: calls the C++ writer detour, then
;                  resumes the poller at the block exit. The block never runs
;                  in the poller's own frame any more.
;   block exit  -> MIF_InlineWriterExit: returns to MIF_RunInlineWriter when
;                  the block ran in its frame (cookie match), otherwise
;                  continues the poller.
;
; MIF_RunInlineWriter is the "original writer" the C++ detour calls: it builds
; a frame laid out exactly like the poller's (push rbx; sub rsp,70h; the same
; nonvolatile save slots) and enters the block through the Detours trampoline.
; Because the layouts match, the game's own unwind data for the block
; describes this frame correctly, and the unwind data below describes it from
; our side, so exception dispatch and crash-dump stack walks stay intact.
;
; The block uses [rsp+30h..40h) as scratch and only shadow space below that;
; the cookie lives at [rsp+28h], a slot neither the block nor the poller's
; unwind data uses.

EXTERN MIF_WriterDetour:PROC
EXTERN MIF_inkSystemPtr:QWORD
EXTERN MIF_blockTrampoline:QWORD
EXTERN MIF_exitTrampoline:QWORD

COOKIE EQU 4D4946577269746Bh       ; "MIFWritk", xor'ed with rsp
COOKIE_SLOT EQU 28h

.code

; Reached by the Detours jump at the block entry, inside the poller's frame
; (rsp 16-byte aligned: the poller's prologue is push rbx; sub rsp,70h).
; Volatile registers and flags are dead here: the block's first instructions
; overwrite them and its exit path does not read them. The unwind codes
; describe the poller frame this stub runs in, plus its own shadow space.
MIF_InlineWriterEntry PROC FRAME
    .pushreg rbx
    .allocstack 70h
    .savereg rdi, 60h
    .savereg r12, 58h
    .savereg rsi, 68h
    .savereg rbp, 98h
    .savereg r15, 40h
    .savereg r13, 50h
    sub rsp, 20h
    .allocstack 20h
    .endprolog
    mov rcx, MIF_inkSystemPtr
    mov rcx, [rcx]
    call MIF_WriterDetour
    add rsp, 20h
    jmp qword ptr [MIF_exitTrampoline]   ; poller continues at the block exit
MIF_InlineWriterEntry ENDP

; void MIF_RunInlineWriter(void* inkSystem) - runs the original block once.
; The argument is unused: the block loads the InkSystem singleton itself.
MIF_RunInlineWriter PROC FRAME
    push rbx
    .pushreg rbx
    sub rsp, 70h
    .allocstack 70h
    mov [rsp+60h], rdi
    .savereg rdi, 60h
    mov [rsp+58h], r12
    .savereg r12, 58h
    mov [rsp+68h], rsi
    .savereg rsi, 68h
    mov [rsp+98h], rbp                   ; caller's home area, as in the poller
    .savereg rbp, 98h
    mov [rsp+40h], r15
    .savereg r15, 40h
    mov [rsp+50h], r13
    .savereg r13, 50h
    .endprolog
    mov rax, COOKIE
    xor rax, rsp
    mov [rsp+COOKIE_SLOT], rax
    jmp qword ptr [MIF_blockTrampoline]  ; returns via MIF_InlineWriterExit
MIF_RunInlineWriter ENDP

; Reached by the Detours jump at the block exit. rax is dead here (the
; poller's next instruction overwrites it).
MIF_InlineWriterExit PROC
    mov rax, COOKIE
    xor rax, rsp
    cmp [rsp+COOKIE_SLOT], rax
    jne PassThrough
    mov qword ptr [rsp+COOKIE_SLOT], 0
    mov rdi, [rsp+60h]                   ; MIF_RunInlineWriter's epilogue
    mov r12, [rsp+58h]
    mov rsi, [rsp+68h]
    mov rbp, [rsp+98h]
    mov r15, [rsp+40h]
    mov r13, [rsp+50h]
    add rsp, 70h
    pop rbx
    ret
PassThrough:
    jmp qword ptr [MIF_exitTrampoline]
MIF_InlineWriterExit ENDP

END
