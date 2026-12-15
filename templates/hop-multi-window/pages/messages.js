const channel = new BroadcastChannel("window-studio")
const input = document.querySelector("input")
const list = document.querySelector("ol")

function show({ from, message }) {
  const item = document.createElement("li")
  item.textContent = from + " · " + message
  list.append(item)
  item.scrollIntoView()
}

channel.onmessage = event => show(event.data)
document.querySelector("form").onsubmit = event => {
  event.preventDefault()
  if (!input.value.trim()) return
  const data = { from: document.title, message: input.value }
  show(data)
  channel.postMessage(data)
  input.value = ""
  input.focus()
}
channel.postMessage({ from: document.title, message: "Joined" })
window.addEventListener("pagehide", () => channel.close())
