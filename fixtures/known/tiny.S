// Two tiny functions and the loop that calls them, one instruction a line.
// Each imul waits for the one before, across calls, so the 16 of them set the time of an iteration:
// 4 in tiny_a and 12 in tiny_b, 3 cycles each on current x86-64. The loop runs beside that chain.
// Instructions an iteration: tiny_loop 6, tiny_a 5, tiny_b 13.
    .text
    .globl tiny_a
    .type tiny_a,@function
    .p2align 6
tiny_a:
    imul %rsi, %rdi
    imul %rsi, %rdi
    imul %rsi, %rdi
    imul %rsi, %rdi
    ret
    .size tiny_a, .-tiny_a

    .globl tiny_b
    .type tiny_b,@function
    .p2align 6
tiny_b:
    imul %rsi, %rdi
    imul %rsi, %rdi
    imul %rsi, %rdi
    imul %rsi, %rdi
    imul %rsi, %rdi
    imul %rsi, %rdi
    imul %rsi, %rdi
    imul %rsi, %rdi
    imul %rsi, %rdi
    imul %rsi, %rdi
    imul %rsi, %rdi
    imul %rsi, %rdi
    ret
    .size tiny_b, .-tiny_b

// uint64_t tiny_loop(uint64_t iterations, uint64_t x)
    .globl tiny_loop
    .type tiny_loop,@function
    .p2align 6
tiny_loop:
    push %rbp
    mov %rsp, %rbp
    mov %rdi, %rcx
    mov %rsi, %rdi
    mov $3, %esi
1:
    call tiny_a
    call tiny_b
    dec %rcx
    jnz 1b
    mov %rdi, %rax
    pop %rbp
    ret
    .size tiny_loop, .-tiny_loop
    .section .note.GNU-stack,"",@progbits
