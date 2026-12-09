/* C-хост threads-плагина: загружает библиотеку и вызывает экспорт из двух своих
 * потоков. Хост не знает про язык — только два символа: cvn_plugin_init и
 * cvn_plugin_run.
 *
 * Смысл примера: в DLL нет fiber-исполнителя, поэтому каждый вызов плагина
 * сам создаёт ОС-потоки (два потока + мьютекс внутри), а хост просто ждёт
 * возврата вызова. Библиотеку можно выгружать только после join потоков —
 * здесь вызовы синхронные, поэтому dlclose/FreeLibrary безопасен после них. */
#include <stdio.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#include <pthread.h>
#endif

typedef int (*plugin_init_fn)(void);
typedef int (*plugin_run_fn)(void);

typedef struct {
  plugin_run_fn run;
  int rc;
} call_arg;

#ifdef _WIN32
static DWORD WINAPI call_run(LPVOID p) {
  call_arg *a = (call_arg *)p;
  a->rc = a->run();
  return 0;
}
#else
static void *call_run(void *p) {
  call_arg *a = (call_arg *)p;
  a->rc = a->run();
  return NULL;
}
#endif

int main(int argc, char **argv) {
  const char *path = argc > 1 ? argv[1] : NULL;
  plugin_run_fn run_fn;
  plugin_init_fn init_fn;
  call_arg a1;
  call_arg a2;

#ifdef _WIN32
  HMODULE lib;
  HANDLE h1;
  HANDLE h2;
  if (path == NULL)
    path = "plugin.dll";
  lib = LoadLibraryA(path);
  if (lib == NULL) {
    fprintf(stderr, "host: LoadLibrary(%s) failed: %lu\n", path,
            (unsigned long)GetLastError());
    return 1;
  }
  init_fn = (plugin_init_fn)(void *)GetProcAddress(lib, "cvn_plugin_init");
  run_fn = (plugin_run_fn)(void *)GetProcAddress(lib, "cvn_plugin_run");
#else
  void *lib;
  pthread_t t1;
  pthread_t t2;
  if (path == NULL)
    path = "plugin.so";
  lib = dlopen(path, RTLD_NOW);
  if (lib == NULL) {
    fprintf(stderr, "host: dlopen(%s) failed: %s\n", path, dlerror());
    return 1;
  }
  init_fn = (plugin_init_fn)(void *)dlsym(lib, "cvn_plugin_init");
  run_fn = (plugin_run_fn)(void *)dlsym(lib, "cvn_plugin_run");
#endif

  if (init_fn == NULL || run_fn == NULL) {
    fprintf(stderr, "host: в плагине нет cvn_plugin_init/cvn_plugin_run\n");
#ifdef _WIN32
    FreeLibrary(lib);
#else
    dlclose(lib);
#endif
    return 1;
  }

  if (init_fn() != 0) {
    fprintf(stderr, "host: cvn_plugin_init вернул ошибку\n");
    return 1;
  }

  a1.run = run_fn;
  a1.rc = -1;
  a2.run = run_fn;
  a2.rc = -1;

#ifdef _WIN32
  h1 = CreateThread(NULL, 0, call_run, &a1, 0, NULL);
  h2 = CreateThread(NULL, 0, call_run, &a2, 0, NULL);
  if (h1 == NULL || h2 == NULL) {
    fprintf(stderr, "host: не удалось создать потоки\n");
    return 1;
  }
  (void)WaitForSingleObject(h1, INFINITE);
  (void)WaitForSingleObject(h2, INFINITE);
  (void)CloseHandle(h1);
  (void)CloseHandle(h2);
  FreeLibrary(lib);
#else
  if (pthread_create(&t1, NULL, call_run, &a1) != 0 ||
      pthread_create(&t2, NULL, call_run, &a2) != 0) {
    fprintf(stderr, "host: не удалось создать потоки\n");
    return 1;
  }
  (void)pthread_join(t1, NULL);
  (void)pthread_join(t2, NULL);
  (void)dlclose(lib);
#endif

  if (a1.rc != 0 || a2.rc != 0) {
    fprintf(stderr, "host: cvn_plugin_run вернул %d/%d\n", a1.rc, a2.rc);
    return 1;
  }
  printf("plugin-dll-ok\n");
  return 0;
}
