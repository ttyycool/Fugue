//! A file of this computer for an agent on a remote host: its server keeps it
//! (`fugue_conversations::attachments`) and the prompt names its path there.
use super::{FugueClient, TerminalPane};
use fugue_conversations::attachments;
use std::{path::Path, sync::Arc};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum UploadError {
    Disconnected,
    OldServer,
    TooLarge,
    Folder,
    Failed,
}

impl UploadError {
    pub(crate) fn message(self, zh: bool) -> &'static str {
        match (self, zh) {
            (Self::Disconnected, true) => "远端主机未连接，附件没有传过去",
            (Self::Disconnected, false) => "The remote host is not connected, so the attachment was not sent.",
            (Self::OldServer, true) => "远端主机的 Fugue Server 版本过旧，更新后才能添加附件",
            (Self::OldServer, false) => "Update the Fugue Server on the remote host to add attachments there.",
            (Self::TooLarge, true) => "附件超过 12 MB，无法传到远端主机",
            (Self::TooLarge, false) => "Attachments for a remote host can be 12 MB at most.",
            (Self::Folder, true) => "文件夹无法传到远端主机，请添加文件",
            (Self::Folder, false) => "A folder cannot be sent to a remote host. Add files instead.",
            (Self::Failed, true) => "附件没能传到远端主机，请重试",
            (Self::Failed, false) => "The attachment could not be sent to the remote host. Try again.",
        }
    }
}

impl TerminalPane {
    /// The connection of a pane whose terminal runs on a remote host.
    pub(crate) fn remote_client(&self) -> Option<Arc<FugueClient>> {
        self.agent_client().filter(|client| client.host_id.is_some())
    }
}

/// Blocking: one request per piece of the file. The path on the host.
pub(crate) fn upload(client: &FugueClient, name: &str, bytes: &[u8]) -> Result<String, UploadError> {
    if bytes.len() > attachments::MAX_BYTES {
        return Err(UploadError::TooLarge);
    }
    if !client.is_connected() {
        return Err(UploadError::Disconnected);
    }
    let features = crate::remote::runtime()
        .block_on(client.settings_features())
        .map_err(|_| UploadError::Disconnected)?;
    if !features.iter().any(|f| f == attachments::FEATURE) {
        return Err(UploadError::OldServer);
    }
    attachments::send(name, bytes, |piece| client.call_rpc(attachments::METHOD, piece))
        .ok()
        .filter(|path| !path.chars().any(char::is_control))
        .ok_or(UploadError::Failed)
}

pub(crate) fn upload_file(client: &FugueClient, path: &Path) -> Result<String, UploadError> {
    let found = std::fs::metadata(path).map_err(|_| UploadError::Failed)?;
    if found.is_dir() {
        return Err(UploadError::Folder);
    }
    if found.len() > attachments::MAX_BYTES as u64 {
        return Err(UploadError::TooLarge);
    }
    let bytes = std::fs::read(path).map_err(|_| UploadError::Failed)?;
    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or_default();
    upload(client, name, &bytes)
}
