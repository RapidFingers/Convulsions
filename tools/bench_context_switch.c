/* Микробенч переключения контекста: ucontext (POSIX) / SwitchToFiber (Windows).
 *
 * Пинг-понг двух контекстов: каждый круг — два переключения (туда и обратно).
 * Печатает ns_per_switch и общее число переключений.
 *
 * Сборка:
 *   POSIX:  gcc -O2 -std=c11 -o bench_context_switch bench_context_switch.c
 *   Windows: gcc -O2 -std=c11 -o bench_context_switch.exe bench_context_switch.c
 */
#define _WIN32_WINNT 0x0601
#ifndef _WIN32
#define _DEFAULT_SOURCE 1
#endif

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <sys/mman.h>
#include <time.h>
#include <ucontext.h>
#endif

static int64_t now_ns(void) {
#ifdef _WIN32
  LARGE_INTEGER f, c;
  QueryPerformanceFrequency(&f);
  QueryPerformanceCounter(&c);
  return (int64_t)((double)c.QuadPart * 1e9 / (double)f.QuadPart);
#else
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000000000LL + (int64_t)ts.tv_nsec;
#endif
}

#ifdef _WIN32
static LPVOID g_main_fiber;
static volatile int g_stop;

static VOID CALLBACK other_fiber(LPVOID p) {
  (void)p;
  while (!g_stop)
    SwitchToFiber(g_main_fiber);
}
#else
static ucontext_t g_main_ctx;
static ucontext_t g_other_ctx;
static volatile int g_stop;

static void other_main(void) {
  while (!g_stop)
    swapcontext(&g_other_ctx, &g_main_ctx);
}

#if defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__))
#define BENCH_ASM_SWITCH 1
static void *g_asm_main_sp;
static void *g_asm_other_sp;
extern void bench_asm_switch(void **save_sp, void *new_sp);
__asm__(
    ".text\n"
    ".globl bench_asm_switch\n"
    ".type bench_asm_switch,@function\n"
    "bench_asm_switch:\n"
    "  pushq %rbp\n"
    "  pushq %rbx\n"
    "  pushq %r12\n"
    "  pushq %r13\n"
    "  pushq %r14\n"
    "  pushq %r15\n"
    "  movq %rsp, (%rdi)\n"
    "  movq %rsi, %rsp\n"
    "  popq %r15\n"
    "  popq %r14\n"
    "  popq %r13\n"
    "  popq %r12\n"
    "  popq %rbx\n"
    "  popq %rbp\n"
    "  ret\n"
    ".size bench_asm_switch, .-bench_asm_switch\n");

static void asm_other_main(void) {
  while (!g_stop)
    bench_asm_switch(&g_asm_other_sp, g_asm_main_sp);
}
#endif
#endif

int main(int argc, char **argv) {
  long rounds = 200000;
  int use_asm = 0;
  int argi = 1;
#ifndef _WIN32
  if (argc > 1 && strcmp(argv[1], "asm") == 0) {
    use_asm = 1;
    argi = 2;
  }
#endif
  if (argc > argi)
    rounds = strtol(argv[argi], NULL, 10);
  if (rounds < 1)
    rounds = 200000;

#ifndef _WIN32
#ifndef BENCH_ASM_SWITCH
  use_asm = 0;
#endif
  if (use_asm) {
#ifdef BENCH_ASM_SWITCH
    char *stack;
    size_t stack_size = 256 * 1024;
    uintptr_t top;
    uintptr_t *sp;
    int64_t t0, t1;
    long i;
    stack = (char *)mmap(NULL, stack_size, PROT_READ | PROT_WRITE,
                         MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (stack == MAP_FAILED) {
      perror("mmap");
      return 2;
    }
    top = ((uintptr_t)stack + stack_size) & ~(uintptr_t)15;
    sp = (uintptr_t *)(top - 64);
    sp[6] = (uintptr_t)asm_other_main;
    g_asm_other_sp = (void *)sp;
    g_stop = 0;
    t0 = now_ns();
    for (i = 0; i < rounds; i++)
      bench_asm_switch(&g_asm_main_sp, g_asm_other_sp);
    t1 = now_ns();
    munmap(stack, stack_size);
    printf("backend=asm\n");
    printf("rounds=%ld switches=%ld ns_per_switch=%.2f\n", rounds,
           rounds * 2, (double)(t1 - t0) / (double)(rounds * 2));
    return 0;
#endif
  }
#endif

#ifdef _WIN32
  (void)argc;
  {
    LPVOID other;
    int64_t t0, t1;
    long i;
    g_main_fiber = ConvertThreadToFiber(NULL);
    if (g_main_fiber == NULL) {
      fprintf(stderr, "ConvertThreadToFiber failed\n");
      return 2;
    }
    other = CreateFiber(0, (LPFIBER_START_ROUTINE)other_fiber, NULL);
    if (other == NULL) {
      fprintf(stderr, "CreateFiber failed\n");
      return 2;
    }
    t0 = now_ns();
    for (i = 0; i < rounds; i++) {
      g_stop = 0;
      SwitchToFiber(other);
    }
    t1 = now_ns();
    DeleteFiber(other);
    ConvertFiberToThread();
    printf("backend=switchtofiber\n");
    printf("rounds=%ld switches=%ld ns_per_switch=%.2f\n", rounds,
           rounds * 2, (double)(t1 - t0) / (double)(rounds * 2));
  }
#else
  (void)argc;
  {
    char *stack;
    size_t stack_size = 256 * 1024;
    long i;
    int64_t t0, t1;
    stack = (char *)mmap(NULL, stack_size, PROT_READ | PROT_WRITE,
                         MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (stack == MAP_FAILED) {
      perror("mmap");
      return 2;
    }
    if (getcontext(&g_other_ctx) != 0) {
      perror("getcontext");
      return 2;
    }
    g_other_ctx.uc_stack.ss_sp = stack;
    g_other_ctx.uc_stack.ss_size = stack_size;
    g_other_ctx.uc_link = NULL;
    makecontext(&g_other_ctx, other_main, 0);

    t0 = now_ns();
    for (i = 0; i < rounds; i++) {
      g_stop = 0;
      swapcontext(&g_main_ctx, &g_other_ctx);
    }
    t1 = now_ns();
    munmap(stack, stack_size);
    printf("backend=ucontext\n");
    printf("rounds=%ld switches=%ld ns_per_switch=%.2f\n", rounds,
           rounds * 2, (double)(t1 - t0) / (double)(rounds * 2));
  }
#endif
  return 0;
}
