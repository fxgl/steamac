/* semtest: semaphore behaviour an application can observe, and the cost of create+close, for
 * comparing a stock ntdll.so with one that pools unused semaphore handles. Lines starting
 * with INFO or TIMING may differ between the two; every other line must be identical.
 * Build: x86_64-w64-mingw32-gcc -O2 -o semtest.exe semtest.c
 * Run in the guest, once per tool and with WINE_SEM_POOL=0 as a third case, each on its own prefix:
 *   STEAM_COMPAT_CLIENT_INSTALL_PATH=~/.local/share/Steam STEAM_COMPAT_DATA_PATH=<prefix> \
 *   ~/.local/share/Steam/steamapps/common/SteamLinuxRuntime_4-arm64/run -- <tool>/proton runinprefix semtest.exe */
#include <windows.h>
#include <stdio.h>
#include <limits.h>

static volatile LONG violations;

static int count_of(HANDLE semaphore)
{
    /* drains and restores: how many waits succeed without blocking */
    int n = 0, i;
    while (WaitForSingleObject(semaphore, 0) == WAIT_OBJECT_0) n++;
    for (i = 0; i < n; i++) ReleaseSemaphore(semaphore, 1, NULL);
    return n;
}

/* several parameter sets at once: each new semaphore must have exactly its own count and maximum */
static DWORD WINAPI stress_mixed(LPVOID arg)
{
    static const LONG maxima[] = { 5, 7, INT_MAX };
    static const DWORD rights[] = { SEMAPHORE_ALL_ACCESS, SYNCHRONIZE | SEMAPHORE_MODIFY_STATE };
    unsigned int seed = (unsigned int)(ULONG_PTR)arg * 40503u + 7;
    int i;
    for (i = 0; i < 60000; i++) {
        seed = seed * 1664525u + 1013904223u;
        LONG initial = (seed >> 8) % 3, max = maxima[(seed >> 12) % 3];
        HANDLE s = CreateSemaphoreExW(NULL, initial, max, NULL, 0, rights[(seed >> 16) & 1]);
        if (!s) { InterlockedIncrement(&violations); continue; }
        if (((seed >> 20) & 3) == 0) {
            LONG n = 0;
            while (WaitForSingleObject(s, 0) == WAIT_OBJECT_0) n++;
            if (n != initial) InterlockedIncrement(&violations);
            if (max != INT_MAX && (!ReleaseSemaphore(s, max, NULL) || ReleaseSemaphore(s, 1, NULL))) InterlockedIncrement(&violations);
        }
        if (!CloseHandle(s)) InterlockedIncrement(&violations);
    }
    return 0;
}

static DWORD WINAPI stress(LPVOID arg)
{
    unsigned int seed = (unsigned int)(ULONG_PTR)arg * 2654435761u + 1;
    int i;
    for (i = 0; i < 150000; i++) {
        seed = seed * 1664525u + 1013904223u;
        HANDLE s = CreateSemaphoreW(NULL, 0, INT_MAX, NULL);
        if (!s) { InterlockedIncrement(&violations); continue; }
        switch ((seed >> 24) & 7) {
        case 0: /* a new semaphore must be empty */
            if (WaitForSingleObject(s, 0) != WAIT_TIMEOUT) InterlockedIncrement(&violations);
            break;
        case 1: /* leave it signalled when closing: the next owner must not see that */
            if (!ReleaseSemaphore(s, 3, NULL)) InterlockedIncrement(&violations);
            break;
        case 2:
            if (!ReleaseSemaphore(s, 1, NULL) || WaitForSingleObject(s, 0) != WAIT_OBJECT_0 ||
                WaitForSingleObject(s, 0) != WAIT_TIMEOUT) InterlockedIncrement(&violations);
            break;
        default: /* most are never touched, as in the game */
            break;
        }
        if (!CloseHandle(s)) InterlockedIncrement(&violations);
    }
    return 0;
}

int main(void)
{
    HANDLE a, b, d;
    DWORD flags = 0, before = 0, after = 0, error;
    LARGE_INTEGER freq, t0, t1;
    SECURITY_ATTRIBUTES inherit = { sizeof(inherit), NULL, TRUE };
    HANDLE threads[8];
    int i;

    a = CreateSemaphoreW(NULL, 0, INT_MAX, NULL); CloseHandle(a);
    b = CreateSemaphoreW(NULL, 0, INT_MAX, NULL);
    printf("INFO handle value reused after an unused close: %d\n", a == b);
    printf("fresh semaphore is empty: %d\n", count_of(b) == 0);
    CloseHandle(b);

    a = CreateSemaphoreW(NULL, 0, 10, NULL); ReleaseSemaphore(a, 3, NULL); CloseHandle(a);
    b = CreateSemaphoreW(NULL, 0, 10, NULL);
    printf("released then closed, next one is empty: %d\n", count_of(b) == 0);
    CloseHandle(b);

    a = CreateSemaphoreW(NULL, 2, 10, NULL); WaitForSingleObject(a, 0); CloseHandle(a);
    b = CreateSemaphoreW(NULL, 2, 10, NULL);
    printf("waited then closed, next one has its initial count: %d\n", count_of(b) == 2);
    CloseHandle(b);

    a = CreateSemaphoreW(NULL, 0, INT_MAX, NULL);
    printf("first close: %d\n", CloseHandle(a) != 0);
    SetLastError(0); i = CloseHandle(a); error = GetLastError();
    printf("second close fails with invalid handle: %d\n", !i && error == ERROR_INVALID_HANDLE);

    /* Uses of a closed handle. They only fail reliably while nothing else has been given the
     * same handle value, so no handle is created between the close and the uses. */
    a = CreateSemaphoreW(NULL, 0, 5, NULL); CloseHandle(a);
    SetLastError(0); i = ReleaseSemaphore(a, 1, NULL); error = GetLastError();
    printf("release through a closed handle fails: %d\n", !i && error == ERROR_INVALID_HANDLE);
    printf("wait on a closed handle fails: %d\n", WaitForSingleObject(a, 0) == WAIT_FAILED);
    printf("wait for several with a closed handle fails: %d\n", WaitForMultipleObjects(1, &a, FALSE, 0) == WAIT_FAILED);
    printf("flagging a closed handle fails: %d\n", !SetHandleInformation(a, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT));
    printf("duplicating a closed handle fails: %d\n", !DuplicateHandle(GetCurrentProcess(), a, GetCurrentProcess(), &d, 0, FALSE, DUPLICATE_SAME_ACCESS));
    printf("closing duplication of a closed handle fails: %d\n", !DuplicateHandle(GetCurrentProcess(), a, GetCurrentProcess(), &d, 0, FALSE, DUPLICATE_SAME_ACCESS | DUPLICATE_CLOSE_SOURCE));
    b = CreateSemaphoreW(NULL, 0, 5, NULL);
    printf("after stale uses, next one is empty: %d\n", count_of(b) == 0);
    CloseHandle(b);

    /* a wait for several objects that the server has to do: the port has no in-process sync */
    d = CreateIoCompletionPort(INVALID_HANDLE_VALUE, NULL, 0, 0);
    a = CreateSemaphoreW(NULL, 1, 5, NULL);
    { HANDLE both[2] = { d, a }; i = WaitForMultipleObjects(2, both, FALSE, 0); }
    CloseHandle(a);
    b = CreateSemaphoreW(NULL, 1, 5, NULL);
    printf("consumed in a mixed wait (result %d), next one has its initial count: %d\n", i, count_of(b) == 1);
    CloseHandle(b); CloseHandle(d);

    a = CreateSemaphoreW(NULL, 0, 5, NULL); d = CreateEventW(NULL, TRUE, TRUE, NULL);
    i = SignalObjectAndWait(a, d, 0, FALSE);
    CloseHandle(a);
    b = CreateSemaphoreW(NULL, 0, 5, NULL);
    printf("signalled by SignalObjectAndWait (result %d), next one is empty: %d\n", i, count_of(b) == 0);
    CloseHandle(b); CloseHandle(d);

    a = CreateSemaphoreW(NULL, 1, 5, NULL);
    i = MsgWaitForMultipleObjects(1, &a, FALSE, 0, 0);
    CloseHandle(a);
    b = CreateSemaphoreW(NULL, 1, 5, NULL);
    printf("consumed by MsgWaitForMultipleObjects (result %d), next one has its initial count: %d\n", i, count_of(b) == 1);
    CloseHandle(b);

    { /* duplicated through a real handle to this process, not the pseudo handle */
        HANDLE self = OpenProcess(PROCESS_DUP_HANDLE, FALSE, GetCurrentProcessId());
        a = CreateSemaphoreW(NULL, 0, 5, NULL);
        i = DuplicateHandle(self, a, GetCurrentProcess(), &d, 0, FALSE, DUPLICATE_SAME_ACCESS);
        CloseHandle(a); ReleaseSemaphore(d, 1, NULL);
        b = CreateSemaphoreW(NULL, 0, 5, NULL);
        printf("duplicate made through a real process handle (%d) keeps its object: %d\n", i, count_of(b) == 0 && count_of(d) == 1);
        CloseHandle(b); CloseHandle(d); CloseHandle(self);
    }

    { /* more unused semaphores closed together than the pool has room for */
        HANDLE many[100]; int j, ok = 1;
        for (i = 0; i < 100; i++) many[i] = CreateSemaphoreW(NULL, 0, INT_MAX, NULL);
        for (i = 0; i < 100; i++) CloseHandle(many[i]);
        for (i = 0; i < 100; i++) many[i] = CreateSemaphoreW(NULL, 0, INT_MAX, NULL);
        for (i = 0; i < 100; i++) {
            if (!many[i] || WaitForSingleObject(many[i], 0) != WAIT_TIMEOUT) ok = 0;
            for (j = 0; j < i; j++) if (many[j] == many[i]) ok = 0;
        }
        for (i = 0; i < 100; i++) CloseHandle(many[i]);
        printf("100 closed together, 100 new ones are empty and distinct: %d\n", ok);
    }

    a = CreateSemaphoreW(NULL, 0, 1, NULL); CloseHandle(a);
    b = CreateSemaphoreW(NULL, 0, 5, NULL);
    i = ReleaseSemaphore(b, 5, NULL); SetLastError(0);
    printf("maximum is the requested one: %d\n", i && !ReleaseSemaphore(b, 1, NULL) && GetLastError() == ERROR_TOO_MANY_POSTS);
    CloseHandle(b);

    a = CreateSemaphoreW(NULL, 0, 5, NULL);
    DuplicateHandle(GetCurrentProcess(), a, GetCurrentProcess(), &d, 0, FALSE, DUPLICATE_SAME_ACCESS);
    CloseHandle(a); ReleaseSemaphore(d, 1, NULL);
    b = CreateSemaphoreW(NULL, 0, 5, NULL);
    printf("duplicate keeps its object, next one is separate: %d\n", count_of(b) == 0 && count_of(d) == 1);
    CloseHandle(b); CloseHandle(d);

    a = CreateSemaphoreW(NULL, 0, 5, NULL);
    DuplicateHandle(GetCurrentProcess(), a, GetCurrentProcess(), &d, 0, FALSE, DUPLICATE_SAME_ACCESS | DUPLICATE_CLOSE_SOURCE);
    SetLastError(0); i = CloseHandle(a); error = GetLastError();
    /* INFO only: the duplicate may get the value the source just gave up, and then this close is valid */
    printf("INFO close of a source closed by duplication failed: %d (duplicate has the same value: %d)\n", !i && error == ERROR_INVALID_HANDLE, a == d);
    CloseHandle(d);

    a = CreateSemaphoreW(NULL, 0, 5, NULL); SetHandleInformation(a, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT); CloseHandle(a);
    b = CreateSemaphoreW(NULL, 0, 5, NULL); GetHandleInformation(b, &flags);
    printf("inherit flag does not leak to the next one: %d\n", flags == 0);
    CloseHandle(b);

    a = CreateSemaphoreW(&inherit, 0, 5, NULL); GetHandleInformation(a, &flags);
    printf("inheritable semaphore is inheritable: %d\n", (flags & HANDLE_FLAG_INHERIT) != 0);
    CloseHandle(a);
    b = CreateSemaphoreW(NULL, 0, 5, NULL); GetHandleInformation(b, &flags);
    printf("and the next plain one is not: %d\n", flags == 0);
    CloseHandle(b);

    a = CreateSemaphoreW(NULL, 0, 5, NULL); SetHandleInformation(a, HANDLE_FLAG_PROTECT_FROM_CLOSE, HANDLE_FLAG_PROTECT_FROM_CLOSE);
    i = CloseHandle(a);
    SetHandleInformation(a, HANDLE_FLAG_PROTECT_FROM_CLOSE, 0);
    printf("protected handle refuses to close, then closes: %d\n", !i && CloseHandle(a));

    a = CreateSemaphoreA(NULL, 0, 5, "fx-semtest-named"); b = CreateSemaphoreA(NULL, 0, 5, "fx-semtest-named"); error = GetLastError();
    printf("named semaphores are shared: %d\n", a && b && error == ERROR_ALREADY_EXISTS && ReleaseSemaphore(a, 1, NULL) && count_of(b) == 1);
    CloseHandle(a); CloseHandle(b);

    printf("invalid parameters rejected: %d\n", !CreateSemaphoreW(NULL, 2, 1, NULL) && !CreateSemaphoreW(NULL, 0, 0, NULL));

    { /* calls that only read through a handle must not see a closed one either */
        typedef LONG (WINAPI *compare_objects_fn)(HANDLE, HANDLE);
        compare_objects_fn compare_objects = (compare_objects_fn)GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "NtCompareObjects");
        HANDLE self = OpenProcess(PROCESS_DUP_HANDLE, FALSE, GetCurrentProcessId());
        char descriptor[256]; DWORD needed = 0, info = 0;
        b = CreateSemaphoreW(NULL, 0, 5, NULL);
        a = CreateSemaphoreW(NULL, 0, 5, NULL);
        printf("handle information of an open handle: %d\n", GetHandleInformation(a, &info) != 0);
        printf("an open handle is the same object as itself: %d\n", compare_objects(a, a) == 0);
        CloseHandle(a);
        SetLastError(0); i = GetHandleInformation(a, &info); error = GetLastError();
        printf("handle information of a closed handle fails: %d\n", !i && error == ERROR_INVALID_HANDLE);
        printf("comparing a closed handle fails: %d %d\n", compare_objects(a, b) == (LONG)0xC0000008, compare_objects(b, a) == (LONG)0xC0000008);
        printf("security of a closed handle fails: %d\n", !GetKernelObjectSecurity(a, OWNER_SECURITY_INFORMATION, descriptor, sizeof(descriptor), &needed));
        printf("duplicating a closed handle through a real process handle fails: %d\n", !DuplicateHandle(self, a, GetCurrentProcess(), &d, 0, FALSE, DUPLICATE_SAME_ACCESS));
        CloseHandle(b); CloseHandle(self);
    }

    { /* a wait for several that fails on a closed handle must not consume the open one before it */
        HANDLE pair[2];
        pair[0] = CreateSemaphoreW(NULL, 1, 5, NULL);
        pair[1] = CreateSemaphoreW(NULL, 1, 5, NULL); CloseHandle(pair[1]);
        i = WaitForMultipleObjects(2, pair, FALSE, 0);
        printf("wait for an open and a closed handle fails (%d) and consumes nothing: %d\n", i == (int)WAIT_FAILED, count_of(pair[0]) == 1);
        printf("single wait on the closed one fails: %d\n", WaitForSingleObject(pair[1], 0) == WAIT_FAILED);
        CloseHandle(pair[0]);
    }

    { /* more closed semaphores of one kind than the pool holds must not keep another kind out of it */
        HANDLE first_kind[40]; int ok = 1;
        for (i = 0; i < 40; i++) first_kind[i] = CreateSemaphoreW(NULL, 0, 1, NULL);
        for (i = 0; i < 40; i++) CloseHandle(first_kind[i]);
        QueryPerformanceFrequency(&freq); QueryPerformanceCounter(&t0);
        for (i = 0; i < 20000; i++) CloseHandle(CreateSemaphoreW(NULL, 2, 7, NULL));
        QueryPerformanceCounter(&t1);
        printf("TIMING create+close of a second kind after 40 of a first kind were closed: %.0f ns per pair\n", (double)(t1.QuadPart - t0.QuadPart) * 1e9 / freq.QuadPart / 20000);
        a = CreateSemaphoreW(NULL, 2, 7, NULL); b = CreateSemaphoreW(NULL, 0, 1, NULL);
        if (count_of(a) != 2 || count_of(b) != 0) ok = 0;
        if (!ReleaseSemaphore(b, 1, NULL) || ReleaseSemaphore(b, 1, NULL)) ok = 0;
        if (!ReleaseSemaphore(a, 5, NULL) || ReleaseSemaphore(a, 1, NULL)) ok = 0;
        printf("both kinds keep their own count and maximum afterwards: %d\n", ok);
        CloseHandle(a); CloseHandle(b);
    }

    /* handle values are given out lowest first, so a leak would push new ones up */
    for (i = 0; i < 100000; i++) CloseHandle(CreateSemaphoreW(NULL, 0, INT_MAX, NULL));
    d = CreateEventW(NULL, FALSE, FALSE, NULL);
    printf("no handle leak over 100000 pairs: %d\n", (ULONG_PTR)d < 0x1000);
    printf("INFO next handle value after them: %#lx\n", (unsigned long)(ULONG_PTR)d);
    CloseHandle(d);
    (void)before; (void)after;

    for (i = 0; i < 8; i++) threads[i] = CreateThread(NULL, 0, stress, (LPVOID)(ULONG_PTR)(i + 1), 0, NULL);
    WaitForMultipleObjects(8, threads, TRUE, INFINITE);
    printf("8 threads x 150000 mixed create/use/close, violations: %ld\n", (long)violations);
    for (i = 0; i < 8; i++) { CloseHandle(threads[i]); threads[i] = CreateThread(NULL, 0, stress_mixed, (LPVOID)(ULONG_PTR)(i + 1), 0, NULL); }
    WaitForMultipleObjects(8, threads, TRUE, INFINITE);
    printf("8 threads x 60000 with three maxima, three initial counts and two access masks, violations: %ld\n", (long)violations);

    QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&t0);
    for (i = 0; i < 300000; i++) CloseHandle(CreateSemaphoreW(NULL, 0, INT_MAX, NULL));
    QueryPerformanceCounter(&t1);
    printf("TIMING create+close, unused: %.0f ns per pair\n", (double)(t1.QuadPart - t0.QuadPart) * 1e9 / freq.QuadPart / 300000);
    QueryPerformanceCounter(&t0);
    for (i = 0; i < 100000; i++) { a = CreateSemaphoreW(NULL, 0, INT_MAX, NULL); ReleaseSemaphore(a, 1, NULL); WaitForSingleObject(a, 0); CloseHandle(a); }
    QueryPerformanceCounter(&t1);
    printf("TIMING create+release+wait+close: %.0f ns per round\n", (double)(t1.QuadPart - t0.QuadPart) * 1e9 / freq.QuadPart / 100000);
    return violations != 0;
}
