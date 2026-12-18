#include "RetroEngine.hpp"

#if !RETRO_USE_ORIGINAL_CODE

#if RETRO_PLATFORM == RETRO_WIN
#include "Windows.h"
#endif

void parseArguments(int argc, char *argv[])
{
    for (int a = 0; a < argc; ++a) {
        const char *find = "";

        find = strstr(argv[a], "stage=");
        if (find) {
            int b = 0;
            int c = 6;
            while (find[c] && find[c] != ';') Engine.startSceneFolder[b++] = find[c++];
            Engine.startSceneFolder[b] = 0;
        }

        find = strstr(argv[a], "scene=");
        if (find) {
            int b = 0;
            int c = 6;
            while (find[c] && find[c] != ';') Engine.startSceneID[b++] = find[c++];
            Engine.startSceneID[b] = 0;
        }

        find = strstr(argv[a], "console=true");
        if (find) {
            engineDebugMode       = true;
            Engine.devMenu        = true;
            Engine.consoleEnabled = true;
#if RETRO_PLATFORM == RETRO_WIN
            AllocConsole();
            freopen_s((FILE **)stdin, "CONIN$", "w", stdin);
            freopen_s((FILE **)stdout, "CONOUT$", "w", stdout);
            freopen_s((FILE **)stderr, "CONOUT$", "w", stderr);
#endif
        }

        find = strstr(argv[a], "usingCWD=true");
        if (find) {
            usingCWD = true;
        }
    }
}
#endif

#if RETRO_PLATFORM == RETRO_iOS
#include <stdlib.h>
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <time.h>
#include <dirent.h>
#include <sys/stat.h>
#include <errno.h>

const char *getDocumentsPath()
{
    static char documentsPath[0x200] = { 0 };
    if (!documentsPath[0]) {
        // $HOME is the app's sandbox container on iOS
        const char *home = getenv("HOME");
        snprintf(documentsPath, sizeof(documentsPath), "%s/Documents", home ? home : ".");
    }
    return documentsPath;
}

// ---------------------------------------------------------------------------------------------
// Multi-game library: the launcher (iOS/GameLauncher.mm) picks a game folder before the engine starts.
// Documents/Games/<Game Name>/ holds that game's Data.rsdk (or Data folder), mods, settings.ini and saves/.
// A Data.rsdk at the root of Documents still works and keeps its saves/mods/settings at the root (older installs).
// ---------------------------------------------------------------------------------------------
static char iosGamePath[0x400]  = { 0 };
static char iosSavesPath[0x400] = { 0 };
static char iosGameName[0x100]  = { 0 };

const char *iOSGamePath() { return iosGamePath[0] ? iosGamePath : getDocumentsPath(); }
const char *iOSSavesPath() { return iosSavesPath[0] ? iosSavesPath : iOSGamePath(); }
const char *iOSGameName() { return iosGameName[0] ? iosGameName : "RSDKv4+"; }

void iOSSetGame(const char *folder, const char *name)
{
    if (!folder || !folder[0]) {
        iosGamePath[0] = iosSavesPath[0] = 0;
        return;
    }
    snprintf(iosGamePath, sizeof(iosGamePath), "%s", folder);
    snprintf(iosGameName, sizeof(iosGameName), "%s", name && name[0] ? name : "Game");
    if (strcmp(iosGamePath, getDocumentsPath()) == 0) {
        iosSavesPath[0] = 0; // the root game keeps its saves where they always were
    }
    else {
        snprintf(iosSavesPath, sizeof(iosSavesPath), "%s/saves", iosGamePath);
        mkdir(iosSavesPath, 0755);
    }
}

// ---------------------------------------------------------------------------------------------
// Documents/log.txt: always written on iOS (there is no console), so a user can send it in.
// Kept open for the whole run (unbuffered write() calls, so every line is in the file as soon as it is logged and a
// crash signal can still append a final line). The previous run's log is kept as log-previous.txt.
// Made robust after a user found no log.txt at all:
//  - if log.txt is deleted or replaced while the app runs (Files app, re-copying the folder), lines used to go into the
//    unlinked file and no log.txt existed until the next launch: now the file is re-created;
//  - if it couldn't be opened, nothing was written and nothing said so: now it retries and reports to the system log;
//  - when the size cap was reached, every later line (e.g. the stage that breaks) was silently dropped: now the log is
//    trimmed back to its startup header instead;
//  - it is fsync'ed when the app goes to the background, so it's complete when the user switches to the Files app.
// ---------------------------------------------------------------------------------------------
static int iosLogFD            = -1;
static size_t iosLogBytes      = 0;
static size_t iosLogHeaderSize = 0;
static unsigned iosLogWrites   = 0;
static int iosLogOpenFailures  = 0;
#define IOS_LOG_MAX_BYTES (4 * 1024 * 1024)

static void iOSLogPath(char *path, size_t size, const char *name) { snprintf(path, size, "%s/%s", getDocumentsPath(), name); }

static bool iOSLogOpen(bool truncate)
{
    char path[0x400];
    iOSLogPath(path, sizeof(path), "log.txt");
    iosLogFD = open(path, O_WRONLY | O_CREAT | O_APPEND | (truncate ? O_TRUNC : 0), 0644);
    if (iosLogFD < 0) {
        if (iosLogOpenFailures++ < 3)
            SDL_Log("RSDKv4+: could not open '%s' (errno %d)", path, errno);
        return false;
    }
    struct stat st;
    iosLogBytes = fstat(iosLogFD, &st) == 0 ? (size_t)st.st_size : 0;
    return true;
}

static void iOSLogRaw(const char *text, size_t len)
{
    if (write(iosLogFD, text, len) > 0)
        iosLogBytes += len;
}

void iOSLogWrite(const char *text)
{
    if (!text)
        return;
    ++iosLogWrites;
    if (iosLogFD < 0) {
        // couldn't open it before: try again now and then
        if ((iosLogWrites & 63) != 1 || !iOSLogOpen(false))
            return;
        const char *note = "(log.txt could not be opened earlier; lines before this one are missing)\n";
        iOSLogRaw(note, strlen(note));
        iosLogHeaderSize = iosLogBytes; // the old header isn't in this file
    }
    else {
        // deleted/replaced behind our back? (st_nlink drops to 0 for an unlinked file)
        struct stat st;
        if (fstat(iosLogFD, &st) == 0 && st.st_nlink == 0) {
            close(iosLogFD);
            iosLogFD = -1;
            if (!iOSLogOpen(false))
                return;
            const char *note = "(log.txt was deleted or replaced while the app was running; logging continues here)\n";
            iOSLogRaw(note, strlen(note));
            iosLogHeaderSize = iosLogBytes; // the old header isn't in this file
        }
    }

    size_t len = strlen(text);
    if (iosLogBytes + len + 1 > IOS_LOG_MAX_BYTES) {
        // too big: keep the startup header (device, data pack, revision), drop the middle
        if (iosLogHeaderSize && iosLogHeaderSize < IOS_LOG_MAX_BYTES / 2 && ftruncate(iosLogFD, iosLogHeaderSize) == 0) {
            iosLogBytes      = iosLogHeaderSize;
            const char *note = "\n(... log trimmed here: it reached its size limit, older lines after the header were removed ...)\n\n";
            iOSLogRaw(note, strlen(note));
        }
        else {
            return;
        }
    }
    iOSLogRaw(text, len);
    if (!len || text[len - 1] != '\n')
        iOSLogRaw("\n", 1);
}

// Everything logged so far is the startup header that survives trimming.
void iOSLogMarkHeader() { iosLogHeaderSize = iosLogBytes; }

void iOSLogFlush()
{
    if (iosLogFD >= 0)
        fsync(iosLogFD);
}

void iOSLog(const char *msg, ...)
{
    char buffer[0x400];
    va_list args;
    va_start(args, msg);
    vsnprintf(buffer, sizeof(buffer), msg, args);
    va_end(args);
    iOSLogWrite(buffer);
}

static void iOSCrashHandler(int sig)
{
    if (iosLogFD >= 0) {
        const char *name = "unknown";
        switch (sig) {
            case SIGSEGV: name = "SIGSEGV (bad memory access)"; break;
            case SIGBUS: name = "SIGBUS (bad memory access)"; break;
            case SIGABRT: name = "SIGABRT (abort)"; break;
            case SIGILL: name = "SIGILL (illegal instruction)"; break;
            case SIGFPE: name = "SIGFPE (math error)"; break;
        }
        const char *a = "\n*** CRASH: the app received signal ";
        write(iosLogFD, a, strlen(a));
        write(iosLogFD, name, strlen(name));
        write(iosLogFD, " ***\n", 5);
        fsync(iosLogFD);
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

static void iOSListDocuments()
{
    DIR *d = opendir(iOSGamePath());
    if (!d) {
        iOSLog("Could not open the game folder '%s'", iOSGamePath());
        return;
    }
    iOSLog("Files in the game folder '%s':", iOSGamePath());
    struct dirent *e;
    int count = 0;
    while ((e = readdir(d))) {
        if (e->d_name[0] == '.')
            continue;
        char full[0x400];
        snprintf(full, sizeof(full), "%s/%s", iOSGamePath(), e->d_name);
        struct stat st;
        if (stat(full, &st) == 0 && S_ISDIR(st.st_mode))
            iOSLog("  [folder] %s", e->d_name);
        else
            iOSLog("  %s (%lld bytes)", e->d_name, stat(full, &st) == 0 ? (long long)st.st_size : -1LL);
        ++count;
    }
    if (!count)
        iOSLog("  (empty)");
    closedir(d);
}

void iOSInitLog()
{
    // keep the previous run's log (e.g. the run where something went wrong, if the app was opened again before sending it)
    char path[0x400], prevPath[0x400];
    iOSLogPath(path, sizeof(path), "log.txt");
    iOSLogPath(prevPath, sizeof(prevPath), "log-previous.txt");
    rename(path, prevPath);
    iOSLogOpen(true);

    time_t now = time(NULL);
    char timeBuf[0x40];
    strftime(timeBuf, sizeof(timeBuf), "%Y-%m-%d %H:%M:%S", localtime(&now));
    iOSLog("RSDKv4+ iOS log - %s", timeBuf);
#ifdef DECOMP_VERSION
    iOSLog("Engine version: %s, RSDK revision %d", DECOMP_VERSION, (int)RSDK_REVISION);
#endif
    iOSLog("App folder: %s", getDocumentsPath());

    signal(SIGSEGV, iOSCrashHandler);
    signal(SIGBUS, iOSCrashHandler);
    signal(SIGABRT, iOSCrashHandler);
    signal(SIGILL, iOSCrashHandler);
    signal(SIGFPE, iOSCrashHandler);
}

void iOSLogGameFolder() { iOSListDocuments(); }

// Shows a popup. SDL needs its video subsystem for this on iOS.
void iOSShowMessage(const char *title, const char *message)
{
    iOSLog("[popup] %s: %s", title, message);
    if (!SDL_WasInit(SDL_INIT_VIDEO))
        SDL_InitSubSystem(SDL_INIT_VIDEO);
    SDL_ShowSimpleMessageBox(SDL_MESSAGEBOX_ERROR, title, message, Engine.window);
}

static bool endsWithNoCase(const char *str, const char *suffix)
{
    size_t a = strlen(str), b = strlen(suffix);
    return a >= b && strcasecmp(str + a - b, suffix) == 0;
}

// Reads the first bytes of a file and tells what kind of data pack it is.
// 0 = can't open, 1 = RSDKv4 pack ("RSDKvB"), 2 = RSDKv5 pack (Sonic Origins / Mania), 3 = something else
int iOSCheckDataPack(const char *path)
{
    FILE *f = fopen(path, "rb");
    if (!f)
        return 0;
    char sig[6] = { 0 };
    size_t n    = fread(sig, 1, 6, f);
    fclose(f);
    if (n == 6 && memcmp(sig, "RSDKvB", 6) == 0)
        return 1;
    if (n >= 5 && memcmp(sig, "RSDKv", 5) == 0)
        return 2;
    return 3;
}

// Looks for the data pack in the app folder (cwd = Documents), ignoring upper/lower case.
// Tries the configured name first (Data.rsdk), then any single *.rsdk file, then one folder level down.
// Writes a path relative to Documents into 'out'. Returns true if a file was found.
bool iOSFindDataPack(const char *wantedName, char *out, size_t outSize)
{
    const char *docs = iOSGamePath();
    char foundAny[0x100] = { 0 };
    int rsdkCount        = 0;

    DIR *d = opendir(docs);
    if (d) {
        struct dirent *e;
        while ((e = readdir(d))) {
            if (e->d_name[0] == '.')
                continue;
            if (strcasecmp(e->d_name, wantedName) == 0) {
                snprintf(out, outSize, "%s", e->d_name);
                closedir(d);
                return true;
            }
            if (endsWithNoCase(e->d_name, ".rsdk")) {
                if (!rsdkCount)
                    snprintf(foundAny, sizeof(foundAny), "%s", e->d_name);
                ++rsdkCount;
            }
        }
        closedir(d);
    }

    // "Data.rsdk.zip" style downloads, or an extra extension the Files app added
    d = opendir(docs);
    if (d) {
        struct dirent *e;
        size_t wl = strlen(wantedName);
        while ((e = readdir(d))) {
            if (strncasecmp(e->d_name, wantedName, wl) == 0 && e->d_name[wl] == '.' && !endsWithNoCase(e->d_name, ".zip")) {
                char full[0x400];
                snprintf(full, sizeof(full), "%s/%s", docs, e->d_name);
                if (iOSCheckDataPack(full) == 1) {
                    snprintf(out, outSize, "%s", e->d_name);
                    closedir(d);
                    return true;
                }
            }
        }
        closedir(d);
    }

    if (rsdkCount == 1 && StrComp(wantedName, "Data.rsdk")) {
        snprintf(out, outSize, "%s", foundAny);
        return true;
    }

    // one folder down, e.g. "On My iPhone/RSDKv4+/Sonic 1/Data.rsdk"
    d = opendir(docs);
    if (d) {
        struct dirent *e;
        while ((e = readdir(d))) {
            if (e->d_name[0] == '.' || !strcasecmp(e->d_name, "mods") || !strcasecmp(e->d_name, "Data") || !strcasecmp(e->d_name, "Scripts")
                || !strcasecmp(e->d_name, "Games") || !strcasecmp(e->d_name, "saves"))
                continue;
            char sub[0x400];
            snprintf(sub, sizeof(sub), "%s/%s", docs, e->d_name);
            DIR *sd = opendir(sub);
            if (!sd)
                continue;
            struct dirent *se;
            while ((se = readdir(sd))) {
                if (strcasecmp(se->d_name, wantedName) == 0) {
                    snprintf(out, outSize, "%s/%s", e->d_name, se->d_name);
                    closedir(sd);
                    closedir(d);
                    return true;
                }
            }
            closedir(sd);
        }
        closedir(d);
    }
    return false;
}

// True if a folder exists in the app folder (case-insensitive), e.g. "Scripts" or "Data/Scripts".
bool iOSFolderExists(const char *relPath)
{
    char resolved[0x400];
    snprintf(resolved, sizeof(resolved), "%s", iOSGamePath());
    char tmp[0x200];
    snprintf(tmp, sizeof(tmp), "%s", relPath);
    char *save = NULL;
    for (char *part = strtok_r(tmp, "/", &save); part; part = strtok_r(NULL, "/", &save)) {
        DIR *d = opendir(resolved);
        if (!d)
            return false;
        bool found = false;
        struct dirent *e;
        while ((e = readdir(d))) {
            if (strcasecmp(e->d_name, part) == 0) {
                size_t l = strlen(resolved);
                snprintf(resolved + l, sizeof(resolved) - l, "/%s", e->d_name);
                found = true;
                break;
            }
        }
        closedir(d);
        if (!found)
            return false;
    }
    struct stat st;
    return stat(resolved, &st) == 0 && S_ISDIR(st.st_mode);
}
#endif

#if RETRO_PLATFORM == RETRO_SWITCH
#include <switch.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/errno.h>
#include <arpa/inet.h>
#include <unistd.h>

static int s_nxlinkSock = -1;

static void initNxLink()
{
    if (R_FAILED(socketInitializeDefault()))
        return;

    s_nxlinkSock = nxlinkStdio();
    if (s_nxlinkSock >= 0)
        printf("printf output now goes to nxlink server\n");
    else
        socketExit();
}
#endif

int main(int argc, char *argv[])
{
#if RETRO_PLATFORM == RETRO_SWITCH
    initNxLink();
#endif

#if RETRO_PLATFORM == RETRO_iOS
    // Work out of the app's Documents folder so relative paths (Data.rsdk, settings.ini, saves, mods) resolve there.
    // With UIFileSharingEnabled this folder shows up in the Files app under "On My iPhone".
    mkdir(getDocumentsPath(), 0755);
    chdir(getDocumentsPath());
    iOSInitLog();

    // Game library: pick which game to boot (UIKit, runs before the engine creates its window).
    // The engine can't be torn down and booted again safely, so switching games means closing the app and reopening it.
    {
        char pickedFolder[0x400] = { 0 }, pickedName[0x100] = { 0 };
        if (iOSRunGameLauncher(pickedFolder, sizeof(pickedFolder), pickedName, sizeof(pickedName)))
            iOSSetGame(pickedFolder, pickedName);
        iOSLog("Game: '%s'", iOSGameName());
        iOSLog("Game folder: %s", iOSGamePath());
        iOSLog("Saves folder: %s", iOSSavesPath());
    }
    // Work out of the game's folder so relative paths (Data.rsdk, Data/, settings.ini, mods, Scripts) resolve there.
    if (chdir(iOSGamePath()) != 0)
        iOSLog("WARNING: could not change into the game folder");
    iOSLogGameFolder();

    // Landscape only, and don't turn the phone's motion sensor into a "controller" (that would hide the touch controls)
    SDL_SetHint(SDL_HINT_ORIENTATIONS, "LandscapeLeft LandscapeRight");
    SDL_SetHint(SDL_HINT_ACCELEROMETER_AS_JOYSTICK, "0");
    SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "2");
    // touches are handled as touches; fake mouse clicks made from them would fight the multi-touch controls
    SDL_SetHint(SDL_HINT_TOUCH_MOUSE_EVENTS, "0");
#endif

#if !RETRO_USE_ORIGINAL_CODE
    parseArguments(argc, argv);
#endif

    SDL_SetHint(SDL_HINT_WINRT_HANDLE_BACK_BUTTON, "1");
    Engine.Init();
#if RETRO_PLATFORM == RETRO_iOS
    iOSLog("Init finished, running = %s", Engine.running ? "yes" : "no");
    iOSLogMarkHeader();
    iOSLogFlush();
#endif
    Engine.Run();
#if RETRO_PLATFORM == RETRO_iOS
    iOSLog("Engine stopped, app is exiting");
    iOSLogFlush();
#endif

#if !RETRO_USE_ORIGINAL_CODE
    if (Engine.consoleEnabled) {
#if RETRO_PLATFORM == RETRO_WIN
        FreeConsole();
#endif //! RETRO_PLATFORM == RETRO_WIN
    }
#endif //! !RETRO_USE_ORIGINAL_CODE

#if RETRO_PLATFORM == RETRO_SWITCH
    socketExit();
#endif //! NXLINK

    return 0;
}

#if RETRO_PLATFORM == RETRO_UWP
int __stdcall wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) { return SDL_WinRTRunApp(main, NULL); }
#endif
