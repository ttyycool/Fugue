//! The Windows GPU Engine counters are per process and engine. Use each
//! process's busiest engine, then add Fugue and DWM like AppKit's Total.
use std::collections::{HashMap, VecDeque};

#[derive(Clone, Default)]
pub(super) struct Sample {
    pub values: [f64; 3],
    pub others: Vec<(String, f64)>,
}

#[derive(Default)]
pub(super) struct History(pub VecDeque<Sample>);
impl History {
    pub fn add(&mut self, sample: Sample) {
        if self.0.len() == 120 {
            self.0.pop_front();
        }
        self.0.push_back(sample);
    }
    pub fn stats(&self, index: usize) -> [f64; 3] {
        let Some(last) = self.0.back() else {
            return [0.; 3];
        };
        let values = self.0.iter().map(|s| s.values[index]);
        [
            last.values[index],
            values.clone().sum::<f64>() / self.0.len() as f64,
            values.fold(0., f64::max),
        ]
    }
}

fn aggregate(
    counters: Vec<(String, f64)>,
    own: u32,
    name: impl Fn(u32) -> String,
) -> Option<Sample> {
    let mut processes = HashMap::<u32, f64>::new();

    for (key, usage) in &counters {
        let Some((pid, _engine)) = key.strip_prefix("pid_").and_then(|s| s.split_once('_')) else {
            continue;
        };
        let Ok(pid) = pid.parse() else { continue };
        if !usage.is_finite() || *usage < 0. {
            continue;
        }
        let entry = processes.entry(pid).or_default();
        *entry = entry.max(*usage);
    }
    if processes.is_empty() {
        return None;
    }
    let mut s = Sample::default();
    s.values[0] = processes.remove(&own).unwrap_or_default().min(100.);

    for (pid, load) in processes {
        if load == 0. {
            continue;
        }
        let label = name(pid);
        if label.eq_ignore_ascii_case("dwm.exe") {
            s.values[1] = (s.values[1] + load).min(100.);
        } else if load > 0.05 {
            s.others.push((label, load.min(100.)));
        }
    }
    s.others.sort_by(|a, b| b.1.total_cmp(&a.1));
    s.others.truncate(5);
    s.values[2] = s.values[0] + s.values[1];
    Some(s)
}

#[cfg(windows)]
use windows_sys::Win32::System::Performance::*;
#[derive(Default)]
pub(super) struct Probe {
    query: isize,
    counter: isize,
}
#[cfg(windows)]
impl Drop for Probe {
    fn drop(&mut self) {
        if self.query != 0 {
            unsafe {
                PdhCloseQuery(self.query);
            }
        }
    }
}
#[cfg(windows)]
fn process_name(pid: u32) -> String {
    use windows_sys::Win32::{Foundation::CloseHandle, System::Threading::*};
    let mut path = [0u16; 1024];
    let mut len = path.len() as u32;
    unsafe {
        let handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if !handle.is_null() {
            let ok = QueryFullProcessImageNameW(handle, 0, path.as_mut_ptr(), &mut len);
            CloseHandle(handle);
            if ok != 0 {
                return String::from_utf16_lossy(&path[..len as usize])
                    .rsplit('\\')
                    .next()
                    .unwrap_or_default()
                    .to_owned();
            }
        }
    }
    format!("PID {pid}")
}
impl Probe {
    #[cfg(not(windows))]
    pub fn sample(&mut self) -> Option<Sample> {
        None
    }
    #[cfg(windows)]
    pub fn sample(&mut self) -> Option<Sample> {
        use std::{mem::size_of, ptr};
        unsafe {
            if self.query == 0 && PdhOpenQueryW(ptr::null(), 0, &mut self.query) != 0 {
                return None;
            }
            if self.counter == 0 {
                let key = windows_sys::w!("\\GPU Engine(*)\\Utilization Percentage");
                if PdhAddEnglishCounterW(self.query, key, 0, &mut self.counter) != 0 {
                    return None;
                }
                PdhCollectQueryData(self.query);
                return None;
            }
            if PdhCollectQueryData(self.query) != 0 {
                return None;
            }
            let (mut bytes, mut count) = (0, 0);
            if PdhGetFormattedCounterArrayW(
                self.counter,
                PDH_FMT_DOUBLE,
                &mut bytes,
                &mut count,
                ptr::null_mut(),
            ) != PDH_MORE_DATA
            {
                return None;
            }
            // PDH stores the instance strings in this same, aligned allocation.
            let mut storage = vec![0u64; (bytes as usize).div_ceil(size_of::<u64>())];
            let items = storage.as_mut_ptr().cast::<PDH_FMT_COUNTERVALUE_ITEM_W>();
            if PdhGetFormattedCounterArrayW(
                self.counter,
                PDH_FMT_DOUBLE,
                &mut bytes,
                &mut count,
                items,
            ) != 0
            {
                return None;
            }
            let mut rows = Vec::new();
            for item in std::slice::from_raw_parts(items, count as usize) {
                if item.FmtValue.CStatus > 1 || item.szName.is_null() {
                    continue;
                }
                let mut len = 0;
                while *item.szName.add(len) != 0 {
                    len += 1;
                }
                let key = String::from_utf16_lossy(std::slice::from_raw_parts(item.szName, len));
                rows.push((key, item.FmtValue.Anonymous.doubleValue));
            }
            aggregate(rows, std::process::id(), process_name)
        }
    }
}

#[test]
fn engine_usage_and_rolling_history() {
    let sample = aggregate(
        vec![
            ("pid_7_gpu0".into(), 10.),
            ("pid_7_gpu1".into(), 15.),
            ("pid_8_gpu0".into(), 12.),
            ("pid_9_gpu0".into(), 6.),
        ],
        7,
        |pid| {
            if pid == 8 {
                "dwm.exe".into()
            } else {
                "other".into()
            }
        },
    )
    .unwrap();
    assert_eq!(sample.values, [15., 12., 27.]);
    assert_eq!(sample.others, vec![("other".to_owned(), 6.)]);
    let mut history = History::default();
    history.add(sample);
    for _ in 0..119 {
        history.add(Sample::default());
    }
    assert_eq!(history.stats(0), [0., 0.125, 15.]);
    history.add(Sample::default());
    assert_eq!(history.stats(0), [0., 0., 0.]);
    assert!(aggregate(vec![], 0, |_| unreachable!()).is_none());
}
