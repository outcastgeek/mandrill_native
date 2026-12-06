//! Media Datastar action strings.

/// Escape a value for a single-quoted JavaScript string literal.
#[must_use]
pub fn js_string(value: &str) -> String {
    value
        .replace('\\', "\\\\")
        .replace('\'', "\\'")
        .replace('\n', "\\n")
        .replace('\r', "")
}

/// Lock page scrolling for an overlay.
#[must_use]
pub fn media_scroll_lock_action() -> String {
    SCROLL_LOCK_ACTION.to_owned()
}

pub(super) const SCROLL_LOCK_ACTION: &str = "const html = document.documentElement; const body = document.body; if (html && body) { if (html.dataset.mediaScrollLock !== 'true') { html.dataset.mediaScrollLockPreviousOverflow = html.style.overflow || ''; body.dataset.mediaScrollLockPreviousOverflow = body.style.overflow || ''; } html.dataset.mediaScrollLock = 'true'; body.dataset.mediaScrollLock = 'true'; html.style.overflow = 'hidden'; body.style.overflow = 'hidden'; }";

/// Unlock scrolling once no overlay remains.
#[must_use]
pub fn media_scroll_unlock_when_idle_action() -> String {
    SCROLL_UNLOCK_WHEN_IDLE_ACTION.to_owned()
}

const SCROLL_UNLOCK_WHEN_IDLE_ACTION: &str = "queueMicrotask(() => { const html = document.documentElement; const body = document.body; if (!html || !body || document.querySelector('.media-ui-overlay')) { return; } html.style.overflow = html.dataset.mediaScrollLockPreviousOverflow || ''; body.style.overflow = body.dataset.mediaScrollLockPreviousOverflow || ''; delete html.dataset.mediaScrollLock; delete body.dataset.mediaScrollLock; delete html.dataset.mediaScrollLockPreviousOverflow; delete body.dataset.mediaScrollLockPreviousOverflow; })";

/// Clear a mount and unlock scrolling when idle.
#[must_use]
pub fn media_mount_clear_action(root_id: &str) -> String {
    mount_clear_script(root_id).to_string()
}

pub(super) fn mount_clear_script(root_id: &str) -> impl std::fmt::Display + '_ {
    std::fmt::from_fn(move |output| {
        let root_id = root_id.trim();
        if root_id.is_empty() {
            return Ok(());
        }
        write!(
            output,
            "{}; {SCROLL_UNLOCK_WHEN_IDLE_ACTION}",
            mount_clear_only_script(root_id)
        )
    })
}

/// Clear a mount without the scroll unlock.
#[must_use]
pub fn media_mount_clear_only_action(root_id: &str) -> String {
    mount_clear_only_script(root_id).to_string()
}

fn mount_clear_only_script(root_id: &str) -> impl std::fmt::Display + '_ {
    std::fmt::from_fn(move |output| {
        let root_id = root_id.trim();
        if root_id.is_empty() {
            return Ok(());
        }
        write!(
            output,
            "const mount = document.getElementById('{}'); if (mount) {{ mount.innerHTML = ''; }}",
            MediaJsText(root_id)
        )
    })
}

/// Set an optional signal false and clear the mount.
#[must_use]
pub fn media_dismiss_action(signal: &str, root_id: &str) -> String {
    let signal = signal.trim();
    let base = if signal.is_empty() {
        String::new()
    } else {
        format!("${signal} = false")
    };
    let clear = media_mount_clear_action(root_id);
    if base.is_empty() {
        return clear;
    }
    if clear.is_empty() {
        return base;
    }
    format!("{base}; {clear}")
}

/// Set a picker signal false and clear the picker mount.
#[must_use]
pub fn media_picker_dismiss_action(signal: &str, root_id: &str) -> String {
    media_dismiss_action(signal, root_id)
}

/// Clear the picker mount.
#[must_use]
pub fn media_picker_mount_clear_action(root_id: &str) -> String {
    media_mount_clear_action(root_id)
}

/// Escape a value for the generated inline JavaScript.
#[must_use]
pub fn media_js_string(value: &str) -> String {
    MediaJsText(value).to_string()
}

pub(super) struct MediaJsText<'a>(
    /// Borrowed text to escape in a JavaScript literal.
    pub &'a str,
);
impl std::fmt::Display for MediaJsText<'_> {
    fn fmt(&self, output: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        use std::fmt::Write;
        for character in self.0.chars() {
            match character {
                '\\' => output.write_str("\\\\")?,
                '\'' => output.write_str("\\'")?,
                other => output.write_char(other)?,
            }
        }
        Ok(())
    }
}

/// Format a selected identifier as the existing single-quoted JavaScript text.
pub(super) struct JsSingleQuoted<'a>(
    /// Display value to write as single-quoted JavaScript text.
    pub &'a dyn std::fmt::Display,
);
impl std::fmt::Display for JsSingleQuoted<'_> {
    fn fmt(&self, output: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        use std::fmt::Write;
        struct Writer<'a, 'b>(&'a mut std::fmt::Formatter<'b>);
        impl std::fmt::Write for Writer<'_, '_> {
            fn write_str(&mut self, value: &str) -> std::fmt::Result {
                for character in value.chars() {
                    match character {
                        '\\' => self.0.write_str("\\\\")?,
                        '\'' => self.0.write_str("\\'")?,
                        '\n' => self.0.write_str("\\n")?,
                        '\r' => (),
                        other => self.0.write_char(other)?,
                    }
                }
                Ok(())
            }
        }
        write!(&mut Writer(output), "{}", self.0)
    }
}
