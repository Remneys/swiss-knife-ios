// packages/swiss-knife-ios/Sources/SwissKnifeKSCrash/include/SwissKnifeKSCrash.h
//
// The only surface of the vendored KSCrash copy that the SDK's Swift sees.
//
// Deliberately plain C with `skkscrash_` names and no KSCrash header: KSCrash's
// own headers rewrite every public name through KSCRASH_NAMESPACE macros, and a
// header that pulled them in would leak those macros (and KSCrash's types) into
// every module that imports this one, including a host app that links its own
// KSCrash. Nothing here allocates on a crash path: these run on ordinary
// threads, at install and at next-launch recovery.

#ifndef SWISSKNIFE_KSCRASH_H
#define SWISSKNIFE_KSCRASH_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Install the crash engine: the Mach exception, signal, C++ exception and
/// NSException monitors (and KSCrash's always-on bookkeeping monitors), with
/// reports written under `installPath/Reports`. Process-wide and once only;
/// a second call answers 1 (already installed) and changes nothing.
///
/// Returns KSCrash's install error code: 0 on success.
int32_t skkscrash_install(const char *installPath, const char *appName, int32_t maxReportCount);

/// Point the report readers below at the reports under `installPath` without
/// installing anything: no handler, no new run. For a launch with the engine
/// turned off, which still sends what an earlier launch captured. The same
/// `installPath` and `appName` as the install, which also opens the store; the
/// first one to run decides. Returns 0, or KSCrash's error code.
int32_t skkscrash_openStore(const char *installPath, const char *appName, int32_t maxReportCount);

/// Whether `skkscrash_install` succeeded in this process.
bool skkscrash_isInstalled(void);

/// Turn crash capture off, or back on, without uninstalling anything: the
/// Mach exception, signal, C++ exception and NSException monitors stay
/// installed for the life of the process (putting the previous handlers back
/// would cut off a reporter that chained onto them since), and a disabled one
/// writes nothing and only hands the crash to the handler installed before
/// it. Back on, a monitor KSCrash keeps off under a debugger stays off while
/// one is attached, as at install. A no-op before install.
void skkscrash_setCaptureEnabled(bool enabled);

/// The KSCrash run id of this process (a lowercase UUID), or "" before install.
/// Every report carries the run id of the process that wrote it.
const char *skkscrash_runID(void);

/// How many reports are on disk. This and the readers below answer nothing
/// until an install or `skkscrash_openStore` named the store.
int32_t skkscrash_reportCount(void);

/// Up to `capacity` report ids, oldest first. Returns how many were written.
int32_t skkscrash_reportIDs(int64_t *ids, int32_t capacity);

/// One report as UTF-8 JSON (KSCrash's fixed-up, stitched form), or NULL.
/// Free it with `skkscrash_freeReport`.
char *skkscrash_readReport(int64_t reportID);

void skkscrash_freeReport(char *report);

/// Delete one report and its sidecars.
void skkscrash_deleteReport(int64_t reportID);

/// Delete the per-run sidecar directories (system info and the like, one per
/// launch) of every run that has no report left. Call after the reports have
/// been read; KSCrash itself only does this from its own sending path, which
/// the SDK does not use.
void skkscrash_cleanupOrphanedSidecars(void);

#ifdef __cplusplus
}
#endif

#endif /* SWISSKNIFE_KSCRASH_H */
