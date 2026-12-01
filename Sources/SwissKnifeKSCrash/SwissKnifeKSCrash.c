// packages/swiss-knife-ios/Sources/SwissKnifeKSCrash/SwissKnifeKSCrash.c
//
// The bridge between the SDK and the vendored KSCrash (KSCrash/). Everything
// below runs on ordinary threads; KSCrash's own monitors own the crash path.

// By its path from this file: the pods build without a header map (see the
// podspecs), where only the KSCrash directories are on the search path.
#include "include/SwissKnifeKSCrash.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "KSCrashC.h"
#include "KSCrashCConfiguration.h"
#include "KSCrashMonitor.h"
#include "KSCrashMonitorType.h"
#include "KSCrashMonitor_CPPException.h"
#include "KSCrashMonitor_Lifecycle.h"
#include "KSCrashMonitor_MachException.h"
#include "KSCrashMonitor_NSException.h"
#include "KSCrashMonitor_Resource.h"
#include "KSCrashMonitor_Signal.h"
#include "KSCrashMonitor_System.h"
#include "KSCrashMonitor_UserInfo.h"
#include "KSCrashReportStoreC.h"
#include "KSDebug.h"

/// The fatal monitors the SDK enables. KSCrash adds its required bookkeeping
/// monitors (System, ApplicationState, UserInfo, Resource) on its own.
///
/// Left off on purpose:
/// - Watchdog (hangs) and Termination (OOM / watchdog-kill inference): the
///   SDK's own ANR watchdog covers hangs today, and termination inference needs
///   per-app exclusions (extensions, prewarm, upgrades, the debugger) first.
/// - Zombie: swizzles dealloc for every object, a cost no host signed up for.
/// - UserReported: the SDK reports non-fatal errors itself, and every
///   all-thread capture outside a crash widens KSCrash's open suspend races.
static const KSCrashMonitorType kSKMonitors =
    KSCrashMonitorTypeMachException | KSCrashMonitorTypeSignal | KSCrashMonitorTypeCPPException |
    KSCrashMonitorTypeNSException;

/// Serialises install against reading the store without an install, which
/// registers monitors for the read (see `readUninstalled`).
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static atomic_bool g_installed = false;
/// Set once `g_store` names the report directories, by an install or by
/// `skkscrash_openStore`. The readers below need only this.
static atomic_bool g_storeReady = false;
static char g_reportsPath[1024];
static char g_reportSidecarsPath[1024];
static char g_runSidecarsPath[1024];
static char g_appName[256];
static KSCrashReportStoreCConfiguration g_store;

/// Fill `g_store` once. Caller holds `g_lock`.
static int32_t configureStore(const char *installPath, const char *appName, int32_t maxReportCount)
{
    if (atomic_load(&g_storeReady)) {
        return (int32_t)KSCrashInstallErrorNone;
    }
    // The same three directories kscrash_install derives on its own. The
    // store configuration the readers below pass must name the sidecar
    // directories too: without them `kscrs_readReport` cannot stitch the
    // run's System / Resource sidecars back into the report, and every
    // report comes back with an empty `system` section.
    if (snprintf(g_reportsPath, sizeof(g_reportsPath), "%s/" KSCRS_DEFAULT_REPORTS_FOLDER, installPath) >=
            (int)sizeof(g_reportsPath) ||
        snprintf(g_reportSidecarsPath, sizeof(g_reportSidecarsPath), "%s/Sidecars", installPath) >=
            (int)sizeof(g_reportSidecarsPath) ||
        snprintf(g_runSidecarsPath, sizeof(g_runSidecarsPath), "%s/RunSidecars", installPath) >=
            (int)sizeof(g_runSidecarsPath)) {
        return (int32_t)KSCrashInstallErrorPathTooLong;
    }
    snprintf(g_appName, sizeof(g_appName), "%s", appName);

    g_store = KSCrashReportStoreCConfiguration_Default();
    g_store.appName = g_appName;
    g_store.reportsPath = g_reportsPath;
    g_store.reportSidecarsPath = g_reportSidecarsPath;
    g_store.runSidecarsPath = g_runSidecarsPath;
    g_store.maxReportCount = maxReportCount > 0 ? maxReportCount : 5;
    atomic_store(&g_storeReady, true);
    return (int32_t)KSCrashInstallErrorNone;
}

int32_t skkscrash_install(const char *installPath, const char *appName, int32_t maxReportCount)
{
    if (installPath == NULL || appName == NULL) {
        return (int32_t)KSCrashInstallErrorInvalidParameter;
    }
    pthread_mutex_lock(&g_lock);
    if (atomic_load(&g_installed)) {
        pthread_mutex_unlock(&g_lock);
        return (int32_t)KSCrashInstallErrorAlreadyInstalled;
    }
    int32_t stored = configureStore(installPath, appName, maxReportCount);
    if (stored != (int32_t)KSCrashInstallErrorNone) {
        pthread_mutex_unlock(&g_lock);
        return stored;
    }

    KSCrashCConfiguration config = KSCrashCConfiguration_Default();
    config.monitors = kSKMonitors;
    // kscrash_install copies the store configuration it is given.
    config.reportStoreConfiguration = g_store;
    // Keep `binary_images` to the images a backtrace references: the server
    // needs those for symbolication and nothing else, and a full list (several
    // hundred system images) would be most of every report's bytes.
    config.enableCompactBinaryImages = true;
    // Memory introspection reads object contents near the stack pointer into
    // the report: user data the SDK has no use for.
    config.enableMemoryIntrospection = false;
    config.enableQueueNameSearch = false;
    config.addConsoleLogToReport = false;
    config.printPreviousLogOnStartup = false;

    KSCrashInstallErrorCode result = kscrash_install(appName, installPath, &config);
    if (result == KSCrashInstallErrorNone) {
        atomic_store(&g_installed, true);
    }
    pthread_mutex_unlock(&g_lock);
    return (int32_t)result;
}

int32_t skkscrash_openStore(const char *installPath, const char *appName, int32_t maxReportCount)
{
    if (installPath == NULL || appName == NULL) {
        return (int32_t)KSCrashInstallErrorInvalidParameter;
    }
    pthread_mutex_lock(&g_lock);
    int32_t result = configureStore(installPath, appName, maxReportCount);
    pthread_mutex_unlock(&g_lock);
    return result;
}

bool skkscrash_isInstalled(void) { return atomic_load(&g_installed); }

void skkscrash_setCaptureEnabled(bool enabled)
{
    pthread_mutex_lock(&g_lock);
    if (atomic_load(&g_installed)) {
        // The monitors of `kSKMonitors`.
        const KSCrashMonitorAPI *fatal[] = {
            kscm_machexception_getAPI(),
            kscm_signal_getAPI(),
            kscm_cppexception_getAPI(),
            kscm_nsexception_getAPI(),
        };
        // What kscrash_install decided: no debugger-unsafe monitor while traced.
        bool traced = ksdebug_isBeingTraced();
        for (size_t i = 0; i < sizeof(fatal) / sizeof(fatal[0]); i++) {
            const KSCrashMonitorAPI *api = fatal[i];
            bool unsafe = traced && (api->monitorFlags(api->context) & KSCrashMonitorFlagDebuggerUnsafe);
            api->setEnabled(enabled && !unsafe, api->context);
        }
    }
    pthread_mutex_unlock(&g_lock);
}

const char *skkscrash_runID(void)
{
    if (!atomic_load(&g_installed)) {
        return "";
    }
    const char *runID = kscrash_getRunID();
    return runID != NULL ? runID : "";
}

int32_t skkscrash_reportCount(void)
{
    if (!atomic_load(&g_storeReady)) {
        return 0;
    }
    return (int32_t)kscrs_getReportCount(&g_store);
}

int32_t skkscrash_reportIDs(int64_t *ids, int32_t capacity)
{
    if (!atomic_load(&g_storeReady) || ids == NULL || capacity <= 0) {
        return 0;
    }
    return (int32_t)kscrs_getReportIDs(ids, (int)capacity, &g_store);
}

/// A report read without an install. KSCrash stitches a run's sidecars (the
/// System monitor's device, OS and app section; lifecycle, user info and
/// resource data) into the report through the monitor that wrote them, and
/// only an install registers monitors. So the bookkeeping monitors are
/// registered for the read and removed after it, never enabled: no handler,
/// sidecar or run id comes of it. Removing them matters: a later install
/// registers them again, and only that registration hands them the callbacks
/// the install sets up. Caller holds `g_lock`.
static char *readUninstalled(int64_t reportID)
{
    const KSCrashMonitorAPI *stitchers[] = {
        kscm_system_getAPI(),
        kscm_lifecycle_getAPI(),
        kscm_userinfo_getAPI(),
        kscm_resource_getAPI(),
    };
    enum { kStitcherCount = sizeof(stitchers) / sizeof(stitchers[0]) };
    bool added[kStitcherCount];
    for (int i = 0; i < kStitcherCount; i++) {
        added[i] = kscm_addMonitor(stitchers[i]);
    }
    char *report = kscrs_readReport(reportID, &g_store);
    for (int i = 0; i < kStitcherCount; i++) {
        if (added[i]) {
            kscm_removeMonitor(stitchers[i]);
        }
    }
    return report;
}

char *skkscrash_readReport(int64_t reportID)
{
    if (!atomic_load(&g_storeReady)) {
        return NULL;
    }
    pthread_mutex_lock(&g_lock);
    char *report = atomic_load(&g_installed) ? kscrs_readReport(reportID, &g_store) : readUninstalled(reportID);
    pthread_mutex_unlock(&g_lock);
    return report;
}

void skkscrash_freeReport(char *report) { free(report); }

void skkscrash_deleteReport(int64_t reportID)
{
    if (!atomic_load(&g_storeReady)) {
        return;
    }
    kscrs_deleteReportWithID(reportID, &g_store);
}

void skkscrash_cleanupOrphanedSidecars(void)
{
    if (!atomic_load(&g_storeReady)) {
        return;
    }
    kscrs_cleanupOrphanedRunSidecars(&g_store);
}
