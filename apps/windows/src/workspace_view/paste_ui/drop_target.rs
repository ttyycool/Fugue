//! GPUI's Windows backend accepts only files. Terminal and Agents windows use OLE
//! with the painted pane rectangles, rechecking hit and eligibility at release.
//! Settings windows retain GPUI's own target.
#[cfg(feature = "agents-ui")]
use super::super::deck::Agents;
use super::FugueWorkspace;
use gpui::{
    point, px, AsyncWindowContext, Bounds, Context, Pixels, Point, Styled, WeakEntity, Window,
};
use std::{
    cell::{Cell, RefCell},
    path::PathBuf,
    rc::Rc,
};
use uuid::Uuid;
use windows::{
    core::{implement, w, Ref, Result},
    Win32::{
        Foundation::{HWND, POINT, POINTL},
        Graphics::Gdi::ScreenToClient,
        System::{
            Com::{
                CoCreateInstance, IDataObject, CLSCTX_INPROC_SERVER, DVASPECT_CONTENT, FORMATETC,
                STGMEDIUM, TYMED_HGLOBAL,
            },
            DataExchange::RegisterClipboardFormatW,
            Memory::{GlobalLock, GlobalSize, GlobalUnlock},
            Ole::{
                IDropTarget, IDropTarget_Impl, RegisterDragDrop, ReleaseStgMedium, RevokeDragDrop,
                CF_DIB, CF_DIBV5, CF_HDROP, CF_UNICODETEXT, DROPEFFECT, DROPEFFECT_COPY,
                DROPEFFECT_NONE,
            },
            SystemServices::MODIFIERKEYS_FLAGS,
        },
        UI::Shell::{CLSID_DragDropHelper, DragQueryFileW, IDropTargetHelper, HDROP},
    },
};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Format {
    Files,
    Image(u16),
    Text,
}

pub(crate) enum Payload {
    Files(Vec<PathBuf>),
    Image(Vec<u8>),
    Text(String),
}

#[derive(Default)]
pub(crate) struct Site {
    state: Rc<State>,
    pub(super) pending: Option<gpui::Task<()>>,
    #[cfg(feature = "visual-tests")]
    pub(crate) target: Option<IDropTarget>,
}

#[derive(Default)]
struct State {
    kind: Cell<Option<Format>>,
    regions: RefCell<Vec<(Bounds<Pixels>, Area)>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Area {
    Obscured,
    Restore,
    Terminal(Uuid),
    Pairing(Uuid),
    Card(Uuid),
    Editor(Uuid),
}

impl Site {
    pub(crate) fn clear(&self) {
        self.state.regions.borrow_mut().clear();
    }
    pub(crate) fn measure(&self, area: Area) -> impl gpui::IntoElement + use<> {
        let state = self.state.clone();
        gpui::canvas(
            move |r, w, _| {
                let bounds = r.intersect(&w.content_mask().bounds);
                state.regions.borrow_mut().push((bounds, area));
            },
            |_, _, _, _| {},
        )
        .absolute()
        .inset_0()
    }
    pub(crate) fn install(&mut self, window: &Window, cx: &Context<FugueWorkspace>) -> Result<()> {
        self.register(
            window,
            window.to_async(cx),
            Owner::Workspace(cx.weak_entity()),
        )
    }
    #[cfg(feature = "agents-ui")]
    pub(in crate::workspace_view) fn install_agents(
        &mut self,
        window: &Window,
        cx: &Context<Agents>,
    ) -> Result<()> {
        self.register(window, window.to_async(cx), Owner::Agents(cx.weak_entity()))
    }
    fn register(&mut self, window: &Window, cx: AsyncWindowContext, owner: Owner) -> Result<()> {
        let Some(hwnd) = crate::app_icon::native::hwnd(window) else {
            return Ok(());
        };
        let hwnd = HWND(hwnd as _);
        let helper =
            unsafe { CoCreateInstance(&CLSID_DragDropHelper, None, CLSCTX_INPROC_SERVER) }.ok();
        let target: IDropTarget = Receiver {
            hwnd,
            cx,
            owner,
            state: self.state.clone(),
            helper,
        }
        .into();
        // The HWND already has GPUI's target. The window still owns the OLE
        // registration and revokes it on teardown.
        unsafe {
            RevokeDragDrop(hwnd)?;
            RegisterDragDrop(hwnd, &target)?;
        }
        #[cfg(feature = "visual-tests")]
        {
            self.target = Some(target);
        }
        Ok(())
    }

    #[cfg(feature = "visual-tests")]
    pub(crate) fn composer_bounds(&self, editor: bool) -> Bounds<Pixels> {
        self.state
            .regions
            .borrow()
            .iter()
            .find_map(|(b, area)| match area {
                Area::Card(_) if !editor => Some(*b),
                Area::Editor(_) if editor => Some(*b),
                _ => None,
            })
            .expect("painted composer")
    }
    #[cfg(feature = "visual-tests")]
    pub(crate) fn active(&self) -> bool {
        self.state.kind.get().is_some()
    }
}
impl State {
    fn hit(&self, position: Point<Pixels>, kind: Format) -> Option<Area> {
        let area = self
            .regions
            .borrow()
            .iter()
            .rev()
            .find(|(rect, area)| {
                rect.size.width > px(0.)
                    && rect.size.height > px(0.)
                    && rect.contains(&position)
                    && (*area != Area::Restore
                        || super::super::floating_ui::capsule_contains(*rect, position))
            })
            .map(|(_, area)| *area)?;
        match area {
            Area::Obscured | Area::Restore => None,
            Area::Pairing(_) if kind != Format::Files => None,
            Area::Card(_) if kind == Format::Text => None,
            Area::Terminal(_) if matches!(kind, Format::Image(_)) => None,
            _ => Some(area),
        }
    }
}

pub(crate) fn descriptor(format: u16) -> FORMATETC {
    FORMATETC {
        cfFormat: format,
        dwAspect: DVASPECT_CONTENT.0,
        lindex: -1,
        tymed: TYMED_HGLOBAL.0 as u32,
        ..Default::default()
    }
}

fn offered(data: &IDataObject, images: bool) -> Option<Format> {
    // The shell returns S_FALSE (also a successful HRESULT) for absent
    // formats. Only S_OK means GetData is expected to work.
    let has = |n| {
        n != 0 && unsafe { data.QueryGetData(&descriptor(n)) } == windows::Win32::Foundation::S_OK
    };
    // A promised file can also advertise its display name as text. Never
    // treat that name as the contents of a dragged text selection.
    if has(unsafe { RegisterClipboardFormatW(w!("FileGroupDescriptorW")) } as u16)
        || has(unsafe { RegisterClipboardFormatW(w!("FileGroupDescriptor")) } as u16)
    {
        return None;
    }
    if has(CF_HDROP.0) {
        Some(Format::Files)
    } else {
        if images {
            for id in [
                unsafe { RegisterClipboardFormatW(w!("PNG")) } as u16,
                unsafe { RegisterClipboardFormatW(w!("image/png")) } as u16,
                CF_DIBV5.0,
                CF_DIB.0,
            ] {
                if has(id) {
                    return Some(Format::Image(id));
                }
            }
        }
        has(CF_UNICODETEXT.0).then_some(Format::Text)
    }
}

struct Medium(STGMEDIUM);
impl Drop for Medium {
    fn drop(&mut self) {
        unsafe { ReleaseStgMedium(&mut self.0) }
    }
}

fn unicode(units: &[u16]) -> Option<String> {
    let end = units.iter().position(|u| *u == 0)?;
    if end == 0 {
        return None;
    }
    String::from_utf16(&units[..end])
        .ok()
        .map(|s| s.replace("\r\n", "\n"))
}

fn read(data: &IDataObject, kind: Format) -> Option<Payload> {
    let cf = match kind {
        Format::Files => CF_HDROP.0,
        Format::Image(id) => id,
        Format::Text => CF_UNICODETEXT.0,
    };
    let medium = Medium(unsafe { data.GetData(&descriptor(cf)) }.ok()?);
    if medium.0.tymed != TYMED_HGLOBAL.0 as u32 {
        return None;
    }
    let handle = unsafe { medium.0.u.hGlobal };
    if handle.is_invalid() {
        return None;
    }
    match kind {
        Format::Image(id) => unsafe {
            let len = GlobalSize(handle);
            if !(1..=64 * 1024 * 1024).contains(&len) {
                return None;
            }
            let ptr = GlobalLock(handle).cast::<u8>();
            if ptr.is_null() {
                return None;
            }
            let bytes = std::slice::from_raw_parts(ptr, len).to_vec();
            let _ = GlobalUnlock(handle);
            if id == CF_DIB.0 || id == CF_DIBV5.0 {
                bitmap(&bytes).map(Payload::Image)
            } else {
                bytes
                    .starts_with(b"\x89PNG\r\n\x1a\n")
                    .then_some(Payload::Image(bytes))
            }
        },
        Format::Text => unsafe {
            let len = GlobalSize(handle) / 2;
            if len == 0 || len > isize::MAX as usize / 2 {
                return None;
            }
            let ptr = GlobalLock(handle).cast::<u16>();
            if ptr.is_null() {
                return None;
            }
            let text = unicode(std::slice::from_raw_parts(ptr, len));
            let _ = GlobalUnlock(handle);
            text.map(Payload::Text)
        },
        Format::Files => unsafe {
            let files = HDROP(handle.0);
            let count = DragQueryFileW(files, u32::MAX, None);
            if count == 0 {
                return None;
            }
            let mut paths = Vec::new();
            for index in 0..count {
                let length = DragQueryFileW(files, index, None);
                if !(1..=32767).contains(&length) {
                    return None;
                }
                let mut path = vec![0; length as usize + 1];
                if DragQueryFileW(files, index, Some(&mut path)) != length {
                    return None;
                }
                paths.push(PathBuf::from(
                    String::from_utf16(&path[..length as usize]).ok()?,
                ));
            }
            Some(Payload::Files(paths))
        },
    }
}

// CF_DIB is a packed bitmap without the 14-byte file header. Reuse the
// composer's bounded image decoder on its worker thread, including for V5.
fn bitmap(dib: &[u8]) -> Option<Vec<u8>> {
    let word = |at: usize| u16::from_le_bytes(dib[at..at + 2].try_into().unwrap());
    let dword = |at: usize| u32::from_le_bytes(dib[at..at + 4].try_into().unwrap());
    if dib.len() < 40 {
        return None;
    }
    let header = dword(0) as usize;
    let bits = word(14);
    if !matches!(header, 40 | 52 | 56 | 108 | 124)
        || header > dib.len()
        || word(12) != 1
        || !matches!(bits, 1 | 4 | 8 | 16 | 24 | 32)
    {
        return None;
    }
    let masks = match dword(16) {
        0 => 0,
        3 if bits >= 16 => {
            if header == 40 {
                12
            } else {
                0
            }
        }
        _ => return None,
    };
    let mut colors = dword(32) as usize;
    if bits <= 8 && colors == 0 {
        colors = 1 << bits;
    }
    let offset = (header + masks).checked_add(colors.checked_mul(4)?)?;
    if offset >= dib.len() || dib.len() > 64 * 1024 * 1024 - 14 {
        return None;
    }
    let mut file = Vec::with_capacity(14 + dib.len());
    file.extend_from_slice(b"BM");
    file.extend_from_slice(&((14 + dib.len()) as u32).to_le_bytes());
    file.extend_from_slice(&[0; 4]);
    file.extend_from_slice(&((14 + offset) as u32).to_le_bytes());
    file.extend_from_slice(dib);
    Some(file)
}

enum Owner {
    Workspace(WeakEntity<FugueWorkspace>),
    #[cfg(feature = "agents-ui")]
    Agents(WeakEntity<Agents>),
}

impl Owner {
    fn images(&self) -> bool {
        match self {
            Self::Workspace(_) => false,
            #[cfg(feature = "agents-ui")]
            Self::Agents(_) => true,
        }
    }
}

#[implement(IDropTarget)]
struct Receiver {
    hwnd: HWND,
    cx: AsyncWindowContext,
    owner: Owner,
    state: Rc<State>,
    helper: Option<IDropTargetHelper>,
}

impl Receiver {
    fn leave(&self) {
        if self.state.kind.take().is_some() {
            #[cfg(feature = "agents-ui")]
            if let Owner::Agents(view) = &self.owner {
                let _ = view.update(&mut self.cx.clone(), |v, cx| v.leave_drop(cx));
            }
        }
    }
    fn dispatch(&self, mut p: POINT, payload: Option<Payload>) -> bool {
        let Some(kind) = self.state.kind.get() else {
            return false;
        };
        if !unsafe { ScreenToClient(self.hwnd, &mut p) }.as_bool() {
            return false;
        }
        let view = match &self.owner {
            Owner::Workspace(view) => view,
            #[cfg(feature = "agents-ui")]
            Owner::Agents(view) => {
                return view
                    .update_in(&mut self.cx.clone(), |v, w, cx| {
                        let pos = point(
                            px(p.x as f32 / w.scale_factor()),
                            px(p.y as f32 / w.scale_factor()),
                        );
                        v.composer_drop(self.state.hit(pos, kind), kind, pos, payload, w, cx)
                    })
                    .unwrap_or(false)
            }
        };
        view.update_in(&mut self.cx.clone(), |v, w, cx| {
            let pos = point(
                px(p.x as f32 / w.scale_factor()),
                px(p.y as f32 / w.scale_factor()),
            );
            match self.state.hit(pos, kind) {
                Some(Area::Terminal(id)) => {
                    let Some(pane) = v.drop_pane(id, pos) else {
                        return false;
                    };
                    let Some(payload) = payload else {
                        return true;
                    };
                    let text = match payload {
                        Payload::Image(_) => return false,
                        Payload::Text(text) => text,
                        Payload::Files(files) => {
                            let Some(text) =
                                super::dropped_paths(&files, &pane.program_name.lock().unwrap())
                            else {
                                return false;
                            };
                            text
                        }
                    };
                    v.drop_into_terminal(pane, text, w, cx)
                }
                Some(Area::Pairing(id)) => {
                    let path = match payload {
                        Some(Payload::Files(files)) => files.into_iter().next(),
                        Some(_) => return false,
                        None => None,
                    };
                    v.receive_pairing_file(id, path, cx)
                }
                _ => false,
            }
        })
        .unwrap_or(false)
    }
}

fn point_at(pt: &POINTL) -> POINT {
    POINT { x: pt.x, y: pt.y }
}
fn effect(copy: bool) -> DROPEFFECT {
    if copy {
        DROPEFFECT_COPY
    } else {
        DROPEFFECT_NONE
    }
}

impl IDropTarget_Impl for Receiver_Impl {
    fn DragEnter(
        &self,
        data: Ref<'_, IDataObject>,
        _: MODIFIERKEYS_FLAGS,
        pt: &POINTL,
        out: *mut DROPEFFECT,
    ) -> Result<()> {
        self.leave();
        let data = data.ok()?;
        let p = point_at(pt);
        let copy = unsafe { (*out).contains(DROPEFFECT_COPY) };
        let kind = copy
            .then(|| offered(data, self.owner.images()))
            .flatten();
        self.state.kind.set(kind);
        let result = effect(kind.is_some() && self.dispatch(p, None));
        unsafe {
            *out = result;
            if let Some(h) = &self.helper {
                let _ = h.DragEnter(self.hwnd, data, &p, result);
            }
        }
        Ok(())
    }

    fn DragOver(&self, _: MODIFIERKEYS_FLAGS, pt: &POINTL, out: *mut DROPEFFECT) -> Result<()> {
        let p = point_at(pt);
        let copy = unsafe { (*out).contains(DROPEFFECT_COPY) };
        if !copy {
            #[cfg(feature = "agents-ui")]
            if let Owner::Agents(view) = &self.owner {
                let _ = view.update(&mut self.cx.clone(), |v, cx| v.leave_drop(cx));
            }
        }
        let result = effect(copy && self.dispatch(p, None));
        unsafe {
            *out = result;
            if let Some(h) = &self.helper {
                let _ = h.DragOver(&p, result);
            }
        }
        Ok(())
    }

    fn DragLeave(&self) -> Result<()> {
        self.leave();
        if let Some(h) = &self.helper {
            unsafe {
                let _ = h.DragLeave();
            }
        }
        Ok(())
    }

    fn Drop(
        &self,
        data: Ref<'_, IDataObject>,
        _: MODIFIERKEYS_FLAGS,
        pt: &POINTL,
        out: *mut DROPEFFECT,
    ) -> Result<()> {
        let p = point_at(pt);
        let copy = unsafe { (*out).contains(DROPEFFECT_COPY) };
        let data = data.ok()?;
        let accepted = self.state.kind.get().is_some_and(|kind| {
            if !copy
                || !self.dispatch(p, None)
                || offered(data, self.owner.images()) != Some(kind)
            {
                return false;
            }
            let Some(value) = read(data, kind) else {
                return false;
            };
            self.dispatch(p, Some(value))
        });
        self.leave();
        let result = effect(accepted);
        unsafe {
            *out = result;
            if let Some(h) = &self.helper {
                let _ = h.Drop(data, &p, result);
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bitmap_header_handles_rgb_and_palette_and_refuses_incomplete_data() {
        let mut dib = vec![0; 44];
        dib[0] = 40;
        dib[4] = 1;
        dib[8] = 1;
        dib[12] = 1;
        dib[14] = 24;
        dib[40..43].copy_from_slice(&[12, 67, 93]);
        let bmp = bitmap(&dib).unwrap();
        let decoded = image::load_from_memory(&bmp).unwrap().into_rgb8();
        assert_eq!(decoded.get_pixel(0, 0).0, [93, 67, 12]);
        assert!(bitmap(&dib[..38]).is_none());
        dib[14] = 1;
        assert!(bitmap(&dib).is_none());
        dib.resize(52, 0);
        assert_eq!(bitmap(&dib).unwrap()[10], 62);
        dib[16] = 1;
        assert!(bitmap(&dib).is_none());
    }

    #[test]
    fn unicode_preserves_graphemes_and_normalizes_crlf_once() {
        let text = "fugue 你好 👋\r\n  line 2\r\0unused";
        assert_eq!(
            unicode(&text.encode_utf16().collect::<Vec<_>>()).as_deref(),
            Some("fugue 你好 👋\n  line 2\r")
        );
        assert!(unicode(&[0]).is_none());
        assert!(unicode(&[65, 66]).is_none());
        assert!(unicode(&[0xd800, 0]).is_none());
    }

    #[test]
    fn overlays_shield_only_the_visible_part_of_the_terminal() {
        let id = Uuid::new_v4();
        let s = State::default();
        let pane = Bounds::new(point(px(0.), px(0.)), gpui::size(px(400.), px(280.)));
        let button = Bounds::new(point(px(20.), px(100.)), gpui::size(px(176.), px(30.)));
        let mut layers = s.regions.borrow_mut();
        layers.push((pane, Area::Terminal(id)));
        layers.push((button, Area::Restore));
        drop(layers);
        for kind in [Format::Text, Format::Files] {
            assert_eq!(s.hit(button.center(), kind), None);
            assert_eq!(
                s.hit(point(px(21.), px(101.)), kind),
                Some(Area::Terminal(id))
            );
        }
        let front = Uuid::new_v4();
        s.regions.borrow_mut().push((button, Area::Terminal(front)));
        assert_eq!(
            s.hit(button.center(), Format::Text),
            Some(Area::Terminal(front))
        );
        s.regions.borrow_mut().push((button, Area::Obscured));
        assert_eq!(s.hit(button.center(), Format::Files), None);
        assert_eq!(
            s.hit(point(px(57.), px(96.)), Format::Text),
            Some(Area::Terminal(id))
        );
    }

    #[test]
    fn text_stays_out_of_file_only_targets() {
        let id = Uuid::new_v4();
        let s = State::default();
        let rect = Bounds::new(point(px(10.), px(20.)), gpui::size(px(120.), px(160.)));
        let p = point(px(15.), px(50.));
        s.regions.borrow_mut().push((rect, Area::Terminal(id)));
        assert_eq!(s.hit(p, Format::Text), Some(Area::Terminal(id)));
        s.regions.borrow_mut().push((rect, Area::Obscured));
        assert_eq!(s.hit(p, Format::Text), None);
        s.regions.borrow_mut().push((rect, Area::Pairing(id)));
        assert_eq!(s.hit(p, Format::Text), None);
        assert_eq!(s.hit(p, Format::Files), Some(Area::Pairing(id)));
    }
}
