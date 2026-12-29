//! The Windows Open button enters a folder. Keep that navigation, and
//! expose an explicit way to accept a selection containing folders too.
use std::{cell::RefCell, ffi::OsString, os::windows::ffi::OsStringExt, path::PathBuf, rc::Rc};
use windows::{
    core::{implement, Interface, Ref, Result, BOOL, HRESULT, HSTRING},
    Win32::{
        Foundation::{ERROR_CANCELLED, HWND, S_OK},
        System::{
            Com::{CoCreateInstance, CoTaskMemFree, CLSCTX_INPROC_SERVER},
            SystemServices::SFGAO_FOLDER,
        },
        UI::Shell::*,
    },
};

const ADD_SELECTION: u32 = 1001;

fn paths(items: &IShellItemArray) -> Result<Vec<PathBuf>> {
    let mut paths = Vec::new();
    unsafe {
        for i in 0..items.GetCount()? {
            let item = items.GetItemAt(i)?;
            let name = item.GetDisplayName(SIGDN_FILESYSPATH)?;
            let path = OsString::from_wide(name.as_wide());
            CoTaskMemFree(Some(name.0.cast()));
            paths.push(PathBuf::from(path));
        }
    }
    Ok(paths)
}

fn includes_folder(dialog: &IFileOpenDialog) -> bool {
    unsafe {
        dialog
            .GetSelectedItems()
            .and_then(|items| items.GetAttributes(SIATTRIBFLAGS_OR, SFGAO_FOLDER))
            .is_ok_and(|flags| flags.contains(SFGAO_FOLDER))
    }
}

#[implement(IFileDialogEvents, IFileDialogControlEvents)]
struct Events {
    selected: Rc<RefCell<Option<Vec<PathBuf>>>>,
}

impl IFileDialogControlEvents_Impl for Events_Impl {
    fn OnButtonClicked(&self, controls: Ref<'_, IFileDialogCustomize>, id: u32) -> Result<()> {
        if id != ADD_SELECTION {
            return Ok(());
        }
        let dialog: IFileOpenDialog = controls.ok()?.cast()?;
        if !includes_folder(&dialog) {
            return Ok(());
        }
        unsafe {
            let selected = paths(&dialog.GetSelectedItems()?)?;
            if !selected.is_empty() {
                dialog.Close(S_OK)?;
                self.selected.replace(Some(selected));
            }
        }
        Ok(())
    }

    fn OnItemSelected(&self, _: Ref<'_, IFileDialogCustomize>, _: u32, _: u32) -> Result<()> {
        Ok(())
    }
    fn OnCheckButtonToggled(&self, _: Ref<'_, IFileDialogCustomize>, _: u32, _: BOOL) -> Result<()> {
        Ok(())
    }
    fn OnControlActivating(&self, _: Ref<'_, IFileDialogCustomize>, _: u32) -> Result<()> {
        Ok(())
    }
}

impl IFileDialogEvents_Impl for Events_Impl {
    fn OnSelectionChange(&self, dialog: Ref<'_, IFileDialog>) -> Result<()> {
        let dialog = dialog.ok()?;
        let controls: IFileDialogCustomize = dialog.cast()?;
        let state = if includes_folder(&dialog.cast()?) {
            CDCS_ENABLEDVISIBLE
        } else {
            CDCS_VISIBLE
        };
        unsafe { controls.SetControlState(ADD_SELECTION, state) }
    }

    fn OnFolderChange(&self, dialog: Ref<'_, IFileDialog>) -> Result<()> {
        self.OnSelectionChange(dialog)
    }
    fn OnFileOk(&self, _: Ref<'_, IFileDialog>) -> Result<()> {
        Ok(())
    }
    fn OnFolderChanging(&self, _: Ref<'_, IFileDialog>, _: Ref<'_, IShellItem>) -> Result<()> {
        Ok(())
    }
    fn OnShareViolation(
        &self,
        _: Ref<'_, IFileDialog>,
        _: Ref<'_, IShellItem>,
    ) -> Result<FDE_SHAREVIOLATION_RESPONSE> {
        Ok(FDESVR_DEFAULT)
    }
    fn OnTypeChange(&self, _: Ref<'_, IFileDialog>) -> Result<()> {
        Ok(())
    }
    fn OnOverwrite(
        &self,
        _: Ref<'_, IFileDialog>,
        _: Ref<'_, IShellItem>,
    ) -> Result<FDE_OVERWRITE_RESPONSE> {
        Ok(FDEOR_DEFAULT)
    }
}

// Run on GPUI's foreground COM apartment after releasing the borrowed view.
pub(super) fn choose(owner: isize, cwd: &str, zh: bool) -> Result<Option<Vec<PathBuf>>> {
    let selected = Rc::new(RefCell::new(None));
    unsafe {
        let dialog: IFileOpenDialog =
            CoCreateInstance(&FileOpenDialog, None, CLSCTX_INPROC_SERVER)?;
        dialog.SetOptions(
            dialog.GetOptions()? | FOS_ALLOWMULTISELECT | FOS_FORCEFILESYSTEM
                | FOS_FILEMUSTEXIST | FOS_NOCHANGEDIR,
        )?;
        dialog.SetTitle(&HSTRING::from(if zh {
            "选择要随消息发送的图片或文件"
        } else {
            "Choose images or files to send with the message"
        }))?;
        dialog.SetOkButtonLabel(&HSTRING::from(if zh { "添加" } else { "Add" }))?;
        if std::path::Path::new(cwd).is_absolute() {
            let folder: Result<IShellItem> = SHCreateItemFromParsingName(&HSTRING::from(cwd), None);
            if let Ok(folder) = folder {
                let _ = dialog.SetFolder(&folder);
            }
        }
        let controls: IFileDialogCustomize = dialog.cast()?;
        controls.AddPushButton(ADD_SELECTION, &HSTRING::from(if zh {
            "添加所选项（含文件夹）"
        } else {
            "Add selection including folders"
        }))?;
        controls.SetControlState(ADD_SELECTION, CDCS_VISIBLE)?;
        let handler: IFileDialogEvents = Events { selected: selected.clone() }.into();
        let cookie = dialog.Advise(&handler)?;
        let result = dialog.Show(Some(HWND(owner as _)));
        let _ = dialog.Unadvise(cookie);
        if let Err(err) = result {
            if err.code() == HRESULT::from_win32(ERROR_CANCELLED.0) {
                return Ok(None);
            }
            return Err(err);
        }
        if let Some(mixed) = selected.take() {
            return Ok(Some(mixed));
        }
        Ok(Some(paths(&dialog.GetResults()?)?))
    }
}
