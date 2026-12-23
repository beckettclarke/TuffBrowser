// Global Privacy Control: the page can read the wish that the Sec-GPC header tells the site.
if (navigator.globalPrivacyControl !== true) Object.defineProperty(Navigator.prototype, 'globalPrivacyControl', { get: () => true, configurable: true, enumerable: true });
