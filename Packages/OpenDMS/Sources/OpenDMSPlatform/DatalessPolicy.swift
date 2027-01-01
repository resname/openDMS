import Darwin

/// Whether reading a placeholder makes the system download its content.
public enum DatalessPolicy {
    /// Applies to the whole process from now on, so a check that was forgotten somewhere cannot
    /// start a download by accident. Reading a placeholder then fails with `EDEADLK`. Call it
    /// before any file is touched.
    ///
    /// - Returns: False if the system still downloads.
    public static func disableAutomaticDownloads() -> Bool {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, off = IOPOL_MATERIALIZE_DATALESS_FILES_OFF
        return setiopolicy_np(type, IOPOL_SCOPE_PROCESS, off) == 0 && getiopolicy_np(type, IOPOL_SCOPE_PROCESS) == off
    }
}
