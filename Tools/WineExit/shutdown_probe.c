/* Synthetic reproduction of Wine bug 59178; no game files are used. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#ifdef BUILD_PROBE_DLL
static TP_CLEANUP_GROUP *group;
static TP_CALLBACK_ENVIRON environment;
static HANDLE ready;
static BOOL terminating;

static void marker(const char *text)
{
    DWORD written;
    WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), text, lstrlenA(text), &written, NULL);
}

static void CALLBACK worker(TP_CALLBACK_INSTANCE *instance, void *context, TP_WORK *work)
{
    (void)instance;
    (void)context;
    (void)work;
    SetEvent(ready);
    Sleep(terminating ? INFINITE : 350);
}

__declspec(dllexport) BOOL start_probe(BOOL shutdown)
{
    TP_WORK *work;
    ULONGLONG started;
    terminating = shutdown;
    ready = CreateEventA(NULL, TRUE, FALSE, NULL);
    group = CreateThreadpoolCleanupGroup();
    InitializeThreadpoolEnvironment(&environment);
    SetThreadpoolCallbackCleanupGroup(&environment, group, NULL);
    work = CreateThreadpoolWork(worker, NULL, &environment);
    if (!ready || !group || !work) return FALSE;
    SubmitThreadpoolWork(work);
    if (WaitForSingleObject(ready, 5000) != WAIT_OBJECT_0) return FALSE;
    marker("worker started\n");
    if (!shutdown)
    {
        started = GetTickCount64();
        CloseThreadpoolCleanupGroupMembers(group, FALSE, NULL);
        if (GetTickCount64() - started < 200) return FALSE;
        CloseThreadpoolCleanupGroup(group);
        group = NULL;
        marker("normal cleanup waited for callback\n");
    }
    return TRUE;
}

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, void *reserved)
{
    (void)instance;
    if (reason == DLL_PROCESS_DETACH && reserved && group)
    {
        marker("process detach: cleanup begin\n");
        CloseThreadpoolCleanupGroupMembers(group, FALSE, NULL);
        marker("process detach: cleanup finished\n");
        CloseThreadpoolCleanupGroup(group);
    }
    return TRUE;
}
#else
int main(int argc, char **argv)
{
    HMODULE module = LoadLibraryA("shutdown_probe.dll");
    BOOL (*start)(BOOL);
    (void)argv;
    if (!module) return 10;
    start = (void *)GetProcAddress(module, "start_probe");
    if (!start || !start(argc == 1)) return 11;
    ExitProcess(0);
}
#endif
