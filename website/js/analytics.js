(function () {
  var ENDPOINT = "https://translatehud-d4gl951eo8bef4702-1445578102.ap-shanghai.app.tcloudbase.com/v1/web/event";
  var SESSION_KEY = "translatehud.sid";
  var UTM_KEY = "translatehud.utm";

  function isLocalhost() {
    var host = window.location.hostname || "";
    var proto = window.location.protocol || "";
    if (proto === "file:") return true;
    return host === "localhost" || host === "127.0.0.1" || host === "";
  }

  function debugEnabled() {
    try {
      return new URLSearchParams(window.location.search).get("analytics_debug") === "1";
    } catch (e) {
      return false;
    }
  }

  function enabled() {
    return !isLocalhost() || debugEnabled();
  }

  function getSessionId() {
    try {
      var sid = sessionStorage.getItem(SESSION_KEY);
      if (sid && sid.length >= 8) return sid;
      var arr = new Uint8Array(9);
      if (window.crypto && window.crypto.getRandomValues) {
        window.crypto.getRandomValues(arr);
        sid = Array.from(arr, function (b) { return b.toString(16).padStart(2, "0"); }).join("");
      } else {
        sid = Math.random().toString(36).slice(2) + Date.now().toString(36);
      }
      sessionStorage.setItem(SESSION_KEY, sid);
      return sid;
    } catch (e) {
      return "";
    }
  }

  function getUtm() {
    var result = { source: "", medium: "", campaign: "" };
    try {
      var params = new URLSearchParams(window.location.search);
      var s = (params.get("utm_source") || "").trim().slice(0, 48);
      var m = (params.get("utm_medium") || "").trim().slice(0, 48);
      var c = (params.get("utm_campaign") || "").trim().slice(0, 48);
      if (s || m || c) {
        result = { source: s, medium: m, campaign: c };
        sessionStorage.setItem(UTM_KEY, JSON.stringify(result));
        return result;
      }
      var saved = sessionStorage.getItem(UTM_KEY);
      if (saved) {
        var parsed = JSON.parse(saved);
        if (parsed && typeof parsed === "object") {
          result.source = String(parsed.source || "").slice(0, 48);
          result.medium = String(parsed.medium || "").slice(0, 48);
          result.campaign = String(parsed.campaign || "").slice(0, 48);
        }
      }
    } catch (e) {}
    return result;
  }

  function detectDevice() {
    var ua = navigator.userAgent || "";
    if (/iPad|Tablet|PlayBook|Silk/i.test(ua)) return "tablet";
    if (/Mobi|Android|iPhone|iPod/i.test(ua)) return "mobile";
    return "desktop";
  }

  function detectOs() {
    var ua = navigator.userAgent || "";
    if (/iPhone|iPad|iPod/i.test(ua)) return "ios";
    if (/Android/i.test(ua)) return "android";
    if (/Mac OS X|Macintosh/i.test(ua)) return "macos";
    if (/Windows/i.test(ua)) return "windows";
    if (/Linux/i.test(ua)) return "linux";
    return "other";
  }

  function referrerHost() {
    try {
      if (!document.referrer) return "";
      var u = new URL(document.referrer);
      if (u.hostname === window.location.hostname) return "";
      return u.hostname.toLowerCase().slice(0, 80);
    } catch (e) {
      return "";
    }
  }

  function currentLang() {
    return document.documentElement.getAttribute("data-lang") === "en" ? "en" : "zh";
  }

  function normalizedPage() {
    var p = (window.location.pathname || "/").replace(/\/index\.html$/, "/");
    return p || "/";
  }

  function send(eventName, meta) {
    if (!enabled()) return;
    var utm = getUtm();
    var payload = JSON.stringify({
      event: eventName,
      page: normalizedPage(),
      lang: currentLang(),
      device: detectDevice(),
      os: detectOs(),
      refHost: referrerHost(),
      utmSource: utm.source,
      utmMedium: utm.medium,
      utmCampaign: utm.campaign,
      sessionId: getSessionId(),
      meta: meta && typeof meta === "object" ? meta : {}
    });

    try {
      if (navigator.sendBeacon) {
        var blob = new Blob([payload], { type: "text/plain;charset=UTF-8" });
        if (navigator.sendBeacon(ENDPOINT, blob)) return;
      }
    } catch (e) {}

    try {
      fetch(ENDPOINT, {
        method: "POST",
        mode: "cors",
        credentials: "omit",
        keepalive: true,
        headers: { "Content-Type": "text/plain;charset=UTF-8" },
        body: payload
      }).catch(function () {});
    } catch (e) {}
  }

  window.TranslateHUDAnalytics = {
    track: send
  };

  send("page_view");

  var videoPlayed = false;
  var video = document.querySelector(".intro-video");
  if (video) {
    video.addEventListener("play", function () {
      if (videoPlayed) return;
      videoPlayed = true;
      send("video_play", { lang: currentLang() });
    });
  }

  document.addEventListener("click", function (event) {
    if (event.target.closest("[data-copy-invite]")) {
      send("invite_copy");
      return;
    }
    var toggle = event.target.closest("[data-lang-toggle]");
    if (toggle) {
      var nextLang = currentLang() === "en" ? "zh" : "en";
      send("lang_switch", { to: nextLang });
    }
  });
})();
