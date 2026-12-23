// Only the active paired screenshot session may consume a launch request.
// No caller-supplied bundle IDs, arguments, environment, or process controls.
mod quick_launch {
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    use tokio::sync::Notify;
    static WAKE: Notify = Notify::const_new();

    struct Request {
        picked: Option<Instant>,
        finished: Option<Instant>,
        id: u64,
        bundle: &'static str,
        created: Instant,
        status: i32,
    }
    static SLOT: Mutex<(bool, u64, Option<Request>)> = Mutex::new((false, 0, None));

    pub(super) struct Owner;
    impl Owner {
        pub(super) fn register() -> Option<Self> {
            let mut slot = SLOT.lock().ok()?;
            if slot.0 { return None; }
            slot.0 = true;
            Some(Self)
        }

        pub(super) fn next(&self) -> Option<(u64, &'static str)> {
            let mut slot = SLOT.lock().ok()?;
            let r = slot.2.as_mut()?;
            if r.status != 0 { return None; }
            if r.created.elapsed() > Duration::from_millis(1200) {
                r.status = -1;
                return None;
            }
            r.picked = Some(Instant::now());
            r.status = 2;
            Some((r.id, r.bundle))
        }
    }
    impl Drop for Owner {
        fn drop(&mut self) {
            if let Ok(mut slot) = SLOT.lock() {
                slot.0 = false;
                slot.2 = None;
            }
        }
    }

    /// Start a fixed launch, returning zero when no session can accept it.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_begin(target: u32) -> u64 {
        let bundle = match target {
            1 => "com.apple.mobiletimer",
            2 => "com.spotify.client",
            3 => "com.apple.Maps",
            4 => "com.apple.Preferences",
            5 => "com.apple.calculator",
            6 => "com.apple.mobilesafari",
            7 => "com.apple.mobilenotes",
            8 => "com.apple.MobileSMS",
            9 => "com.apple.mobilephone",
            10 => "com.apple.mobilemail",
            11 => "com.apple.mobileslideshow",
            12 => "com.apple.camera",
            13 => "com.apple.mobilecal",
            14 => "com.apple.reminders",
            15 => "com.apple.Music",
            16 => "com.apple.weather",
            17 => "com.apple.DocumentsApp",
            18 => "com.apple.AppStore",
            19 => "com.apple.shortcuts",
            20 => "net.whatsapp.WhatsApp",
            21 => "com.google.ios.youtube",
            22 => "com.burbn.instagram",
            23 => "com.zhiliaoapp.musically",
            24 => "ph.telegra.Telegraph",
            25 => "com.atebits.Tweetie2",
            26 => "com.apple.MobileAddressBook",
            27 => "com.TranssnetMusic.Boomplay",
            28 => "com.audiomack.iphone",
            29 => "com.facebook.Facebook",
            30 => "com.facebook.Messenger",
            31 => "com.toyopagroup.picaboo",
            32 => "com.google.Gmail",
            33 => "com.google.chrome.ios",
            34 => "com.netflix.Netflix",
            35 => "com.google.Maps",
            36 => "com.vodafone.mpesa.tanzania",
            37 => "com.airtel.africa.selfcare",
            38 => "com.ubercab.UberClient",
            39 => "ee.mtakso.client",
            40 => "com.lemon.lvoverseas",
            41 => "com.truesoftware.TrueCallerOther",
            42 => "com.burbn.barcelona",
            43 => "com.linkedin.LinkedIn",
            44 => "us.zoom.videomeetings",
            45 => "com.google.GoogleMobile",
            46 => "com.shazam.Shazam",
            47 => "com.openai.chat",
            48 => "com.TranssnetMusic.BoomplayLite",
            49 => "net.whatsapp.WhatsAppSMB",
            50 => "com.zeno.music",
            51 => "com.google.ios.ytcreator",
            52 => "com.apple.Bridge",
            53 => "com.apple.Passbook",
            54 => "com.apple.VoiceMemos",
            55 => "com.apple.tv",
            56 => "com.apple.Translate",
            57 => "com.apple.tips",
            58 => "com.apple.TestFlight",
            59 => "ai.suno.ios",
            60 => "com.kiloo.subwaysurfers",
            61 => "com.apple.stocks",
            62 => "com.dapaz.taskflow.9268PFB9CB",
            63 => "com.neurotech.snippe",
            64 => "com.flow.cannon-ball",
            65 => "com.crdbbank.SimBanking",
            66 => "com.selcompesa",
            67 => "com.revenuecat.mobile",
            68 => "com.apple.TVRemoteApp",
            69 => "com.xingin.discover",
            70 => "com.apple.Preview",
            71 => "com.apple.podcasts",
            72 => "com.google.PlayConsole",
            73 => "pinterest",
            74 => "com.apple.Passwords",
            75 => "com.google.NotebookLM",
            76 => "com.apple.news",
            77 => "com.facebook.hatch",
            78 => "com.arthosinc.mozartmobile",
            79 => "com.apple.measure",
            80 => "com.apple.Magnifier",
            81 => "video.like",
            82 => "com.kumo.video",
            83 => "com.apple.journal",
            84 => "com.apple.MobileStore",
            85 => "com.camerasideas.InstaShot",
            86 => "com.apple.Home",
            87 => "com.apple.Health",
            88 => "com.google.photos",
            89 => "com.google.gemini",
            90 => "com.apple.games",
            91 => "com.apple.freeform",
            92 => "com.google.whisk",
            93 => "com.apple.Fitness",
            94 => "com.apple.findmy",
            95 => "com.apple.facetime",
            96 => "host.exp.Exponent",
            97 => "VPDF865G66.com.mobiletrading.platform",
            98 => "com.lemon.dreamina",
            99 => "com.demusapp.app",
            100 => "com.apple.AppStoreConnect",
            101 => "com.apple.compass",
            102 => "com.apple.iBooks",
            103 => "com.bongostream.app",
            104 => "com.progmore.blackhole-splitter",
            105 => "com.google.Authenticator",
            106 => "com.litetube.app",
            107 => "com.alibaba.iAliexpress",
            108 => "com.facebook.MAdMan",
            _ => return 0,
        };
        let Ok(mut slot) = SLOT.lock() else { return 0 };
        if !slot.0 || slot.2.is_some() { return 0; }
        slot.1 = slot.1.wrapping_add(1).max(1);
        slot.2 = Some(Request { id: slot.1, bundle, created: Instant::now(), status: 0, picked: None, finished: None });
        WAKE.notify_one();
        slot.1
    }

    /// Zero pending, one accepted, negative unavailable/connection/rejection/timeout.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_poll(id: u64, clear: bool) -> i32 {
        let Ok(mut slot) = SLOT.lock() else { return -1 };
        let Some(r) = slot.2.as_ref().filter(|r| r.id == id) else { return -1 };
        let status = r.status;
        if clear { slot.2 = None; }
        if status == 2 { 0 } else { status }
    }

    pub(super) fn finish(id: u64, status: i32) {
        if let Ok(mut slot) = SLOT.lock() {
            if let Some(r) = slot.2.as_mut().filter(|r| r.id == id) {
                r.finished = Some(Instant::now());
                r.status = status;
            }
        }
    }

    /// Only advertise the app service when this phone exposes it.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_available() -> bool {
        SLOT.lock().is_ok_and(|slot| slot.0)
    }

    /// Monotonic queue or service time. No app identifiers are recorded.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_ms(id: u64, service: bool) -> i32 {
        let Ok(slot) = SLOT.lock() else { return -1 };
        let Some(r) = slot.2.as_ref().filter(|r| r.id == id) else { return -1 };
        let Some(picked) = r.picked else { return -1 };
        let elapsed = if service {
            r.finished.unwrap_or_else(Instant::now).duration_since(picked)
        } else { picked.duration_since(r.created) };
        elapsed.as_millis().min(i32::MAX as u128) as i32
    }

    pub(super) async fn serve(mut adapter: super::tcp::handle::AdapterHandle,
                              mut handshake: super::RsdHandshake) {
        use idevice::{RsdService, core_device::AppServiceClient};
        use tokio::time::timeout;
        if super::require_prepared_service(&handshake, &AppServiceClient::rsd_service_name()).is_err() {
            return std::future::pending().await;
        }
        let Some(owner) = Owner::register() else { return std::future::pending().await };
        let mut client = None;
        loop {
            // Prewarm when first polled. Never replay a possibly delivered
            // command. Discard an interrupted XPC stream before the next use.
            if client.is_none() {
                client = timeout(Duration::from_millis(850),
                    AppServiceClient::connect_rsd(&mut adapter, &mut handshake)).await.ok().and_then(Result::ok);
            }
            WAKE.notified().await;
            let Some((id, bundle)) = owner.next() else { continue };
            let Some(active) = client.as_mut() else {
                finish(id, -2);
                continue;
            };
            let result = timeout(Duration::from_millis(2500),
                active.launch_application(bundle, &[], false, false, None, None, None)).await;
            let status = match result {
                Ok(Ok(_)) => 1,
                Ok(Err(_)) => -3,
                Err(_) => -4,
            };
            if status != 1 { client = None; }
            finish(id, status);
        }
    }

    #[cfg(test)]
    #[test]
    fn scoped_requests() {
        assert_eq!(skydive_launch_begin(1), 0);
        let owner = Owner::register().unwrap();
        assert!(Owner::register().is_none());
        assert!(skydive_launch_available());
        let rt = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
        rt.block_on(async {
            let id = skydive_launch_begin(3);
            tokio::time::timeout(Duration::from_millis(50), WAKE.notified()).await.unwrap();
            assert_eq!(owner.next(), Some((id, "com.apple.Maps")));
            finish(id, 1);
            assert!(skydive_launch_ms(id, false) >= 0 && skydive_launch_ms(id, true) >= 0);
            skydive_launch_poll(id, true);
        });
        assert_eq!(skydive_launch_begin(999), 0);
        let first = skydive_launch_begin(1);
        assert_ne!(first, 0);
        assert_eq!(skydive_launch_begin(2), 0);
        assert_eq!(owner.next(), Some((first, "com.apple.mobiletimer")));
        assert_eq!(owner.next(), None);
        skydive_launch_poll(first, true);
        let second = skydive_launch_begin(2);
        finish(first, 1);
        assert_eq!(skydive_launch_poll(second, false), 0);
        assert_eq!(owner.next(), Some((second, "com.spotify.client")));
        finish(second, 1);
        assert_eq!(skydive_launch_poll(second, false), 1);
        drop(owner);
        assert!(!skydive_launch_available());
        assert_eq!(skydive_launch_poll(second, false), -1);
    }
}
