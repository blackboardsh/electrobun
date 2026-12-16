type Note = {
	id: string;
	title: string;
	content: string;
	updatedAt: string;
};

const key = "hop.notes";
const notes = new Map<string, Note>(
	(JSON.parse(localStorage.getItem(key) ?? "[]") as Note[]).map(note => [note.id, note]),
);
function persist() {
	localStorage.setItem(key, JSON.stringify([...notes.values()]));
}

// DOM elements
const noteList = document.getElementById("note-list") as HTMLDivElement;
const editorEmpty = document.getElementById("editor-empty") as HTMLDivElement;
const editorActive = document.getElementById("editor-active") as HTMLDivElement;
const noteTitle = document.getElementById("note-title") as HTMLInputElement;
const noteContent = document.getElementById("note-content") as HTMLTextAreaElement;
const exportBtn = document.getElementById("export-btn") as HTMLButtonElement;
const deleteBtn = document.getElementById("delete-btn") as HTMLButtonElement;
const newNoteBtn = document.getElementById("new-note") as HTMLButtonElement;

let currentNoteId: string | null = null;

function loadNotes() {
	renderNoteList([...notes.values()].sort((a, b) => b.updatedAt.localeCompare(a.updatedAt)));
}

function renderNoteList(notes: Note[]) {
	noteList.innerHTML = "";
	for (const note of notes) {
		const item = document.createElement("div");
		item.className = `note-item${note.id === currentNoteId ? " active" : ""}`;
		item.dataset.id = note.id;

		const date = new Date(note.updatedAt);
		const dateStr = date.toLocaleDateString(undefined, {
			month: "short",
			day: "numeric",
		});
		const preview = note.content.slice(0, 60).replace(/\n/g, " ");

		for (const [key, value] of [["title", note.title || "Untitled"], ["date", dateStr], ["preview", preview || "No content"]]) {
			const line = document.createElement("div");
			line.className = "note-item-" + key;
			line.textContent = value;
			item.appendChild(line);
		}
		item.addEventListener("click", () => selectNote(note.id));
		noteList.appendChild(item);
	}
}

function selectNote(id: string) {
	const note = notes.get(id);
	if (!note) return;
	currentNoteId = id;
	noteTitle.value = note.title;
	noteContent.value = note.content;
	editorEmpty.style.display = "none";
	editorActive.style.display = "flex";
	loadNotes();
}

function save() {
	if (!currentNoteId) return;
	notes.set(currentNoteId, {
		id: currentNoteId, title: noteTitle.value,
		content: noteContent.value, updatedAt: new Date().toISOString(),
	});
	persist();
	loadNotes();
}

noteTitle.addEventListener("input", save);
noteContent.addEventListener("input", save);
newNoteBtn.addEventListener("click", () => {
	currentNoteId = Date.now().toString();
	noteTitle.value = "Untitled";
	noteContent.value = "";
	save();
	selectNote(currentNoteId);
	noteTitle.select();
});

exportBtn.addEventListener("click", () => {
	if (!currentNoteId) return;
	const link = document.createElement("a");
	link.download = (noteTitle.value || "note") + ".md";
	link.href = URL.createObjectURL(new Blob([noteContent.value], { type: "text/markdown" }));
	link.click();
	setTimeout(() => URL.revokeObjectURL(link.href), 1000);
});

deleteBtn.addEventListener("click", () => {
	if (!currentNoteId) return;
	notes.delete(currentNoteId);
	currentNoteId = null;
	persist();
	editorEmpty.style.display = "flex";
	editorActive.style.display = "none";
	loadNotes();
});
loadNotes();
