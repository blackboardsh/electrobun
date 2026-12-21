// Single page exports have no native host. The guest owns the in-memory
// file snapshot for the life of this page. No ambient account storage.
window.electrobunMobile = Object.freeze({
  snapshot: () => new Map(),
  persist: () => true,
  shareText: text => navigator.share?.({ text }).catch(() => {}),
})
document.addEventListener('visibilitychange', () => {
  window.dispatchEvent(new Event(document.hidden ? 'spark:suspend' : 'spark:resume'))
})
