/* fxtest: observable behaviour and cost of TlsGetValue and GetCurrentThreadId, for comparing a stock
 * and a patched Proton. Lines starting with TIMING may differ; every other line must be identical.
 * Build: x86_64-w64-mingw32-gcc -O2 -o fxtest.exe fxtest.c */
#include <windows.h>
#include <stdio.h>

static DWORD other_tid;
static void *other_tls;
static DWORD shared_index;

static DWORD WINAPI thread_main(LPVOID arg)
{
    other_tid = GetCurrentThreadId();
    other_tls = TlsGetValue(shared_index);
    return 0;
}

static double ns_per_call(LARGE_INTEGER start, LARGE_INTEGER end, LARGE_INTEGER freq, unsigned long long calls)
{
    return (double)(end.QuadPart - start.QuadPart) * 1e9 / (double)freq.QuadPart / (double)calls;
}

int main(void)
{
    DWORD indexes[100];
    int count = 0, failures = 0, i;
    typedef void *(WINAPI *tls_get_wide)(unsigned long long);
    typedef void *(WINAPI *tls_get)(DWORD);
    typedef DWORD (WINAPI *get_tid)(void);

    DWORD tid = GetCurrentThreadId();
    printf("tid matches GetThreadId: %d\n", tid == GetThreadId(GetCurrentThread()));
    printf("tid matches TEB: %d\n", tid == __readgsdword(0x48));

    for (i = 0; i < 100; i++) {
        DWORD index = TlsAlloc();
        if (index == TLS_OUT_OF_INDEXES) break;
        indexes[count++] = index;
        TlsSetValue(index, (void *)(ULONG_PTR)(0x1000 + index));
    }
    if (count < 80) {
        fprintf(stderr, "fxtest: TlsAlloc returned only %d indices; at least 80 are required\n", count);
        return 1;
    }
    printf("allocated %d indexes, highest %lu\n", count, (unsigned long)indexes[count - 1]);
    for (i = 0; i < count; i++) {
        SetLastError(0xdeadbeef);
        void *value = TlsGetValue(indexes[i]);
        DWORD error = GetLastError();
        if (value != (void *)(ULONG_PTR)(0x1000 + indexes[i]) || error != 0) {
            failures++;
            printf("index %lu: value %p last error %lu\n", (unsigned long)indexes[i], value, (unsigned long)error);
        }
    }
    printf("read-back failures: %d\n", failures);

    /* The index is a DWORD: garbage in the upper half of the register must not matter. */
    /* Through a volatile pointer: the compiler replaces a visibly mistyped call by a trap. */
    volatile tls_get_wide wide_call = (tls_get_wide)(void *)GetProcAddress(GetModuleHandleA("kernelbase.dll"), "TlsGetValue");
    void *wide = wide_call(0xdeadbeef00000000ull | indexes[3]);
    printf("upper half ignored: %d\n", wide == (void *)(ULONG_PTR)(0x1000 + indexes[3]));

    static const DWORD probes[] = { 63, 64, 1087, 1088, 5000, 0xffffffff };
    for (i = 0; i < (int)(sizeof(probes) / sizeof(probes[0])); i++) {
        int allocated = 0, j;
        for (j = 0; j < count; j++) if (indexes[j] == probes[i]) allocated = 1;
        SetLastError(0xdeadbeef);
        void *value = TlsGetValue(probes[i]);
        printf("probe %lu (%s): value %s last error %lu\n", (unsigned long)probes[i], allocated ? "allocated" : "free",
               allocated ? (value == (void *)(ULONG_PTR)(0x1000 + probes[i]) ? "ok" : "WRONG") : (value ? "nonzero" : "null"),
               (unsigned long)GetLastError());
    }

    HMODULE kernel32 = GetModuleHandleA("kernel32.dll"), kernelbase = GetModuleHandleA("kernelbase.dll");
    tls_get by_name32 = (tls_get)GetProcAddress(kernel32, "TlsGetValue"), by_name_base = (tls_get)GetProcAddress(kernelbase, "TlsGetValue");
    get_tid tid_by_name = (get_tid)GetProcAddress(kernel32, "GetCurrentThreadId"), tid_by_base = (get_tid)GetProcAddress(kernelbase, "GetCurrentThreadId");
    printf("via GetProcAddress: tls32 %d tlsbase %d tid32 %d tidbase %d\n",
           by_name32(indexes[5]) == (void *)(ULONG_PTR)(0x1000 + indexes[5]), by_name_base(indexes[70]) == (void *)(ULONG_PTR)(0x1000 + indexes[70]),
           tid_by_name() == tid, tid_by_base() == tid);

    shared_index = indexes[2];
    HANDLE thread = CreateThread(NULL, 0, thread_main, NULL, 0, NULL);
    WaitForSingleObject(thread, INFINITE);
    printf("other thread: different tid %d, own empty slot %d\n", other_tid != tid && other_tid != 0, other_tls == NULL);

    LARGE_INTEGER freq, a, b;
    unsigned long long calls = 20000000ull, sum = 0;
    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&a);
    for (unsigned long long n = 0; n < calls; n++) sum += (ULONG_PTR)TlsGetValue(indexes[n & 31]);
    QueryPerformanceCounter(&b);
    printf("TIMING TlsGetValue %.1f ns/call\n", ns_per_call(a, b, freq, calls));
    QueryPerformanceCounter(&a);
    for (unsigned long long n = 0; n < calls; n++) sum += (ULONG_PTR)TlsGetValue(indexes[64 + (n & 15)]);
    QueryPerformanceCounter(&b);
    printf("TIMING TlsGetValue(index>=64) %.1f ns/call\n", ns_per_call(a, b, freq, calls));
    QueryPerformanceCounter(&a);
    for (unsigned long long n = 0; n < calls; n++) sum += GetCurrentThreadId();
    QueryPerformanceCounter(&b);
    printf("TIMING GetCurrentThreadId %.1f ns/call\n", ns_per_call(a, b, freq, calls));
    QueryPerformanceCounter(&a);
    for (unsigned long long n = 0; n < calls / 4; n++) sum += GetLastError();
    QueryPerformanceCounter(&b);
    printf("TIMING GetLastError (unpatched reference) %.1f ns/call\n", ns_per_call(a, b, freq, calls / 4));
    printf("checksum %llu\n", sum % 1000);
    return failures != 0;
}
