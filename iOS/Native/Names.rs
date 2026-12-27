// Resolve only an exact, unambiguous display name on the already paired device.
// No identifiers supplied by the remote party. No app list crosses the FFI or
// outlives the session: names are read once, kept here and matched here.
use super::*;
use idevice::{core_device::AppServiceClient, installation_proxy::InstallationProxyClient};
use plist::Value;

/// An app the owner could open, as (normalized label, identifier, folder).
type Named = (String, String, String);

fn normalized(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase()
}
fn listed(entries: Vec<Value>) -> Vec<Named> {
    let mut all = Vec::new();
    for app in entries {
        let Some(d)=app.as_dictionary() else {continue};
        let get = |k: &str| d.get(k).and_then(Value::as_string);
        let Some(id)=get("CFBundleIdentifier") else {continue};
        if !matches!(get("ApplicationType"),Some("System"|"User")) ||
           d.get("IsHidden").and_then(Value::as_boolean)==Some(true) ||
           d.get("IsAppClip").and_then(Value::as_boolean)==Some(true) ||
           d.get("SBAppTags").and_then(Value::as_array).is_some_and(|a|a.iter().any(|s|s.as_string()==Some("hidden"))) ||
           get("CFBundlePackageType").is_some_and(|t|t!="APPL") {continue}
        let Some(label)=get("CFBundleDisplayName").filter(|s|!s.is_empty()).or_else(||get("CFBundleName")) else {continue};
        if id.is_empty() || id.len()>255 {continue}
        all.push((normalized(label),id.to_string(),get("Path").unwrap_or_default().to_string()));
    }
    all
}
fn compact(s: &str) -> String {
    s.chars().filter(|c| !c.is_whitespace()).collect::<String>().to_lowercase()
}
fn korean_aliases(wanted: &str) -> &'static [&'static str] {
    match wanted {
        "카카오톡" | "카톡" | "kakaotalk" => &["com.iwilab.kakaotalk", "kakaotalk", "카카오톡"],
        "계산기" | "calculator" => &["com.apple.calculator", "calculator", "계산기"],
        "설정" | "settings" => &["com.apple.preferences", "settings", "설정"],
        "사파리" | "safari" => &["com.apple.mobilesafari", "safari", "사파리"],
        "메모" | "notes" => &["com.apple.mobilenotes", "notes", "메모"],
        "메시지" | "문자" | "messages" => &["com.apple.mobilesms", "messages", "메시지"],
        "전화" | "phone" => &["com.apple.mobilephone", "phone", "전화"],
        "카메라" | "camera" => &["com.apple.camera", "camera", "카메라"],
        "사진" | "앨범" | "photos" => &["com.apple.mobileslideshow", "photos", "사진"],
        "캘린더" | "달력" | "calendar" => &["com.apple.mobilecal", "calendar", "캘린더"],
        "지도" | "애플지도" | "maps" => &["com.apple.maps", "maps", "지도"],
        "메일" | "mail" => &["com.apple.mobilemail", "mail", "메일"],
        "시계" | "알람" | "타이머" | "clock" => &["com.apple.mobiletimer", "clock", "시계"],
        "날씨" | "weather" => &["com.apple.weather", "weather", "날씨"],
        "연락처" | "contacts" => &["com.apple.mobileaddressbook", "contacts", "연락처"],
        "미리알림" | "미리 알림" | "reminders" => &["com.apple.reminders", "reminders", "미리 알림"],
        "앱스토어" | "앱 스토어" | "app store" | "appstore" => &["com.apple.appstore", "app store", "앱 스토어"],
        "파일" | "files" => &["com.apple.documentsapp", "files", "파일"],
        "단축어" | "shortcuts" => &["com.apple.shortcuts", "shortcuts", "단축어"],
        "건강" | "health" => &["com.apple.health", "health", "건강"],
        "지갑" | "월렛" | "wallet" => &["com.apple.passbook", "wallet", "지갑"],
        "네이버" | "naver" => &["com.nhncorp.naversearch", "naver", "네이버"],
        "네이버지도" | "네이버 지도" | "naver map" | "navermap" => &["com.nhncorp.navermap", "naver map", "네이버 지도"],
        "네이버페이" | "네이버 페이" | "naver pay" => &["com.naverfin.payapp", "naver pay", "네이버페이"],
        "토스" | "toss" => &["viva.republica.toss", "toss", "토스"],
        "유튜브" | "youtube" => &["com.google.ios.youtube", "youtube", "유튜브"],
        "유튜브뮤직" | "유튜브 뮤직" | "youtube music" => &["com.google.ios.youtubemusic", "youtube music"],
        "크롬" | "chrome" => &["com.google.chrome.ios", "chrome", "크롬"],
        "인스타그램" | "인스타" | "instagram" => &["com.burbn.instagram", "instagram", "인스타그램"],
        "당근" | "당근마켓" | "karrot" => &["com.towneers.www", "당근", "당근마켓", "karrot"],
        "쿠팡" | "coupang" => &["com.coupang.coupang", "coupang", "쿠팡"],
        "쿠팡이츠" | "쿠팡 이츠" => &["com.coupang.mobile.eats", "쿠팡이츠"],
        "배달의민족" | "배민" | "baemin" => &["com.woowahan.baemin", "배달의민족", "baemin"],
        "카카오맵" | "kakaomap" => &["net.daum.map", "kakaomap", "카카오맵"],
        "카카오페이" | "kakaopay" => &["com.kakaopay.app", "kakaopay", "카카오페이"],
        "카카오t" | "카카오 t" | "카카오택시" => &["com.kakao.taxi", "kakao t", "카카오 t"],
        "카카오뱅크" | "카뱅" | "kakaobank" => &["com.kakaobank.channel", "카카오뱅크", "kakaobank"],
        "스포티파이" | "spotify" => &["com.spotify.client", "spotify"],
        "슬랙" | "slack" => &["com.tinyspeck.chatlyio", "slack"],
        "텔레그램" | "telegram" => &["ph.telegra.telegraph", "telegram", "텔레그램"],
        "디스코드" | "discord" => &["com.hammerandchisel.discord", "discord"],
        "챗지피티" | "chatgpt" => &["com.openai.chat", "chatgpt"],
        "클로드" | "claude" => &["com.anthropic.claude", "claude"],
        "제미나이" | "gemini" => &["com.google.gemini", "gemini"],
        _ => &[],
    }
}
fn resolve(apps: &[Named], requested: &str) -> Option<String> {
    let wanted = normalized(requested);
    if wanted.is_empty() || wanted.len()>240 {return None}
    // 1. Exact normalized display name match.
    let mut found = None;
    for (label,id,_) in apps {
        if *label!=wanted {continue}
        if found.is_some_and(|name: &String| name!=id) {return None}
        found=Some(id);
    }
    if let Some(id) = found {return Some(id.clone())}
    // 2. Direct bundle identifier match (case-insensitive).
    if let Some((_,id,_)) = apps.iter().find(|(_,id,_)| id.eq_ignore_ascii_case(&wanted)) {
        return Some(id.clone());
    }
    // 3. Built-in Korean <-> English / bundle ID aliases.
    let wanted_compact = compact(&wanted);
    let aliases = korean_aliases(&wanted);
    let aliases = if aliases.is_empty() { korean_aliases(&wanted_compact) } else { aliases };
    for alias in aliases {
        if let Some((_,id,_)) = apps.iter().find(|(label,id,_)| id.eq_ignore_ascii_case(alias) || label == alias) {
            return Some(id.clone());
        }
    }
    // 4. Space-insensitive unique display name match.
    let mut loose = None;
    for (label,id,_) in apps {
        if compact(label) != wanted_compact {continue}
        if loose.is_some_and(|name: &String| name!=id) {return None}
        loose=Some(id);
    }
    loose.cloned()
}
/// What a running program belongs to.
#[derive(Debug, PartialEq)]
enum Place { Home, App(String) }
/// `path` is the program's own file. An app's extensions count as the app.
fn place(apps: &[Named], path: &str) -> Option<Place> {
    // System paths may or may not say that they are on the private volume.
    fn plain(path: &str) -> &str {path.strip_prefix("/private").unwrap_or(path)}
    if plain(path)=="/System/Library/CoreServices/SpringBoard.app/SpringBoard" {return Some(Place::Home)}
    apps.iter().find(|(_,_,folder)|!folder.is_empty() && plain(path).strip_prefix(plain(folder).trim_end_matches('/')).is_some_and(|rest|rest.starts_with('/')))
        .map(|(_,id,_)|Place::App(id.clone()))
}
// Only an explicit lookup retries an unavailable read. A successful list,
// including an empty one, is definitive. Leave time for activation inside
// the 4.5 s navigation deadline. Never retry the activation itself.
fn requested_list(mut read: impl FnMut(u64) -> Option<Vec<Named>>) -> Option<Vec<Named>> {
    read(2200).or_else(|| read(1000))
}

/// The session's list, and when it was read.
pub struct FlightNames(Mutex<Option<(Instant, Vec<Named>)>>);

/// A name that isn't in the list may belong to an app installed since.
const STALE: Duration = Duration::from_secs(20);

/// Asks one service without holding the device, so inputs go on meanwhile.
pub(super) fn ask<T: Send, F: std::future::Future<Output = Option<T>>>(device: &RRDevice, budget_ms: u64, work: impl FnOnce(AdapterHandle, RsdHandshake) -> F + Send) -> Option<T> {
    with_room(||{
        let (handle,handshake,stop)={
            let link=device.link.lock().unwrap_or_else(|e|e.into_inner());
            (link.handle.clone(),link.handshake.clone(),Stop(link.stop.0))
        };
        device.runtime.block_on(async {
            if stop.raised() {return Err("cancelled".into())}
            let work=tokio::time::timeout(Duration::from_millis(budget_ms),work(handle,handshake));
            let ended=async {while !stop.raised() {tokio::time::sleep(Duration::from_millis(40)).await}};
            tokio::select! {
                answer=work => answer.ok().flatten().ok_or_else(||"unavailable".to_string()),
                ()=ended => Err("cancelled".into()),
            }
        })
    }).ok()
}
fn fetch(device: &RRDevice, budget_ms: u64) -> Option<Vec<Named>> {
    ask(device,budget_ms,|mut handle,mut handshake| async move {
        let mut service=InstallationProxyClient::connect_rsd(&mut handle,&mut handshake).await.ok()?;
        let fields=["CFBundleIdentifier","CFBundleName","CFBundleDisplayName","ApplicationType","CFBundlePackageType","IsHidden","IsAppClip","SBAppTags","Path"];
        let mut opts=plist::Dictionary::new();
        opts.insert("ApplicationType".into(),Value::String("Any".into()));
        opts.insert("ReturnAttributes".into(),Value::Array(fields.into_iter().map(|s|Value::String(s.into())).collect()));
        Some(listed(service.browse(Some(Value::Dictionary(opts))).await.ok()?))
    })
}
/// The file a process runs. Only the one asked for is looked at.
fn program(device: &RRDevice, pid: u32) -> Option<String> {
    ask(device,1500,|mut handle,mut handshake| async move {
        let mut apps=AppServiceClient::connect_rsd(&mut handle,&mut handshake).await.ok()?;
        let all=apps.list_processes().await.ok()?;
        file_path(&all.into_iter().find(|p|p.pid==pid)?.executable_url?.relative)
    })
}

#[no_mangle]
pub extern "C" fn flight_names_new()->*mut FlightNames {Box::into_raw(Box::new(FlightNames(Mutex::new(None))))}
/// # Safety
/// Single owner, called only once, with no lookup under way.
#[no_mangle]
pub unsafe extern "C" fn flight_names_free(names:*mut FlightNames){
    if !names.is_null(){drop(unsafe{Box::from_raw(names)});}
}
/// Reads the list ahead of the first request. True when it is ready.
/// # Safety
/// Both handles are live.
#[no_mangle]
pub unsafe extern "C" fn flight_names_load(names:*mut FlightNames, device:*mut RRDevice)->bool {
    let (Some(names),Some(device))=(unsafe{names.as_ref()},unsafe{device.as_ref()}) else {return false};
    let mut kept=names.0.lock().unwrap_or_else(|e|e.into_inner());
    if kept.is_none() {*kept=fetch(device,2200).map(|list|(Instant::now(),list));}
    kept.is_some()
}
/// # Safety
/// Both handles are live. Name is a NUL-terminated label.
/// The caller frees the sole matching identifier with rr_string_free.
#[no_mangle]
pub unsafe extern "C" fn flight_resolve_application(names:*mut FlightNames, device:*mut RRDevice, name:*const c_char)->*mut c_char {
    let (Some(names),Some(device))=(unsafe{names.as_ref()},unsafe{device.as_ref()}) else {return std::ptr::null_mut()};
    if name.is_null(){return std::ptr::null_mut()}
    let Ok(name)=unsafe{CStr::from_ptr(name)}.to_str() else {return std::ptr::null_mut()};
    let mut kept=names.0.lock().unwrap_or_else(|e|e.into_inner());
    let known=kept.as_ref().and_then(|(_,list)|resolve(list,name));
    let found=known.or_else(||{
        if kept.as_ref().is_some_and(|(read,_)|read.elapsed()<STALE) {return None}
        let list=requested_list(|budget| fetch(device,budget))?;
        *kept=Some((Instant::now(),list));
        resolve(&kept.as_ref()?.1,name)
    });
    found.map(c_string).unwrap_or(std::ptr::null_mut())
}
/// The label of the app that `pid` belongs to, for the owner's own report when
/// the AI runs on this phone. Null when it can't tell.
/// # Safety
/// Both handles are live. The caller frees the answer with rr_string_free.
#[no_mangle]
pub unsafe extern "C" fn flight_front_name(names:*mut FlightNames, device:*mut RRDevice, pid:i32)->*mut c_char {
    let (Some(list),Some(link))=(unsafe{names.as_ref()},unsafe{device.as_ref()}) else {return std::ptr::null_mut()};
    let Some(path)=u32::try_from(pid).ok().and_then(|pid|program(link,pid)) else {return std::ptr::null_mut()};
    let kept=list.0.lock().unwrap_or_else(|e|e.into_inner());
    let apps=kept.as_ref().map_or(&[][..],|(_,apps)|apps.as_slice());
    match place(apps,&path) {
        Some(Place::Home) => c_string("home screen".into()),
        Some(Place::App(id)) => apps.iter().find(|(_,known,_)|*known==id).map_or(std::ptr::null_mut(),|(label,_,_)|c_string(label.clone())),
        None => std::ptr::null_mut(),
    }
}
/// Brings the app that `pid` belongs to back to the front, or the Home Screen
/// if that is what was there. Null, and nothing happens, when it can't tell.
/// # Safety
/// Both handles are live. The caller frees the answer with rr_string_free.
#[no_mangle]
pub unsafe extern "C" fn flight_bring_back(names:*mut FlightNames, device:*mut RRDevice, pid:i32)->*mut c_char {
    let (Some(list),Some(link))=(unsafe{names.as_ref()},unsafe{device.as_ref()}) else {return std::ptr::null_mut()};
    let found=u32::try_from(pid).ok().and_then(|pid|program(link,pid)).and_then(|path|{
        let mut kept=list.0.lock().unwrap_or_else(|e|e.into_inner());
        if kept.is_none() {*kept=fetch(link,2200).map(|apps|(Instant::now(),apps));}
        place(kept.as_ref().map_or(&[],|(_,apps)|apps.as_slice()),&path)
    });
    match found {
        Some(Place::Home) => unsafe{rr_device_button(device,c"home".as_ptr())},
        Some(Place::App(id)) => CString::new(id).map_or(std::ptr::null_mut(),|id|unsafe{rr_device_activate(device,id.as_ptr())}),
        None => std::ptr::null_mut(),
    }
}
