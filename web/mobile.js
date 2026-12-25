/* QuoteTerminal Web · 设备识别
   只在 <html> 上打标记；所有移动端适配样式/交互都以 html.device-mobile 为准。
   桌面端不命中任何新逻辑，布局与功能保持原样。 */
(function () {
  'use strict';
  var ua = navigator.userAgent || '';
  var maxTouch = navigator.maxTouchPoints || 0;
  var coarse = false;
  try { coarse = window.matchMedia('(pointer: coarse)').matches; } catch (e) {}
  var uaMobile = /Android|iPhone|iPad|iPod|Mobile|Silk|Kindle|BlackBerry|Opera Mini|IEMobile|Windows Phone/i.test(ua)
    || (/Macintosh/i.test(ua) && maxTouch > 1); // iPadOS 桌面模式仍按移动设备处理
  var minWidth = Math.min((window.screen && window.screen.width) || 9999, window.innerWidth || 9999);
  var isTouch = coarse || maxTouch > 0 || ('ontouchstart' in window);
  var isMobile = uaMobile || (isTouch && minWidth <= 820);

  var root = document.documentElement;
  root.classList.add(isMobile ? 'device-mobile' : 'device-desktop');
  root.classList.add(isTouch ? 'has-touch' : 'no-touch');
  root.setAttribute('data-device', isMobile ? 'mobile' : 'desktop');

  window.QTDevice = {
    isMobile: isMobile,
    isTouch: isTouch,
    coarse: coarse,
    uaMobile: uaMobile,
    mobile: function () { return root.classList.contains('device-mobile'); }
  };
})();
