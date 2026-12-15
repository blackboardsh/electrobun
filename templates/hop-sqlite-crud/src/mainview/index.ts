import initSQL from "sql.js/dist/sql-asm.js";

type Todo = {
	id: number;
	title: string;
	completed: number;
	created_at: string;
	updated_at: string;
};

const key = "hop.sqlite.todos";
const ready = initSQL().then(SQL => {
	const stored = localStorage.getItem(key);
	const db = new SQL.Database(stored ? Uint8Array.from(atob(stored), c => c.charCodeAt(0)) : undefined);
	db.run("CREATE TABLE IF NOT EXISTS todos(id INTEGER PRIMARY KEY, title TEXT, completed INTEGER DEFAULT 0, created_at TEXT DEFAULT CURRENT_TIMESTAMP)");
	return db;
});

async function run(sql: string, params: (string | number)[] = []) {
	const db = await ready;
	db.run(sql, params);
	const bytes = db.export();
	let data = "";
	for (let i = 0; i < bytes.length; i += 8192) data += String.fromCharCode(...bytes.subarray(i, i + 8192));
	localStorage.setItem(key, btoa(data));
}

async function list(): Promise<Todo[]> {
	const db = await ready;
	const query = db.prepare("SELECT * FROM todos ORDER BY id DESC");
	const rows: Todo[] = [];
	try {
		while (query.step()) rows.push(query.getAsObject() as Todo);
	} finally {
		query.free();
	}
	return rows;
}

// DOM
const todoInput = document.getElementById("new-todo") as HTMLInputElement;
const addBtn = document.getElementById("add-btn") as HTMLButtonElement;
const todoList = document.getElementById("todo-list") as HTMLUListElement;
const statsDiv = document.getElementById("stats") as HTMLDivElement;
const clearBtn = document.getElementById("clear-completed") as HTMLButtonElement;
const filterBtns = document.querySelectorAll(".filter");

let todos: Todo[] = [];
let currentFilter = "all";

async function loadTodos() {
	todos = await list();
	renderTodos();
	updateStats();
}

function getFilteredTodos(): Todo[] {
	switch (currentFilter) {
		case "active":
			return todos.filter((t) => !t.completed);
		case "completed":
			return todos.filter((t) => t.completed);
		default:
			return todos;
	}
}

function renderTodos() {
	const filtered = getFilteredTodos();

	if (filtered.length === 0) {
		todoList.innerHTML = '<li class="empty-state">No todos to show</li>';
		return;
	}

	todoList.innerHTML = filtered
		.map((todo) => {
			const date = new Date(todo.created_at + "Z");
			const dateStr = date.toLocaleDateString(undefined, {
				month: "short",
				day: "numeric",
			});
			return `
				<li class="todo-item${todo.completed ? " completed" : ""}" data-id="${todo.id}">
					<input type="checkbox" ${todo.completed ? "checked" : ""} />
					<span class="todo-text">${escapeHtml(todo.title)}</span>
					<span class="todo-date">${dateStr}</span>
					<button class="delete-btn">&times;</button>
				</li>
			`;
		})
		.join("");

	// Attach event listeners
	todoList.querySelectorAll(".todo-item").forEach((item) => {
		const id = parseInt((item as HTMLElement).dataset.id!);

		item.querySelector("input[type='checkbox']")!.addEventListener("change", async () => {
			await run("UPDATE todos SET completed = 1 - completed WHERE id = ?", [id]);
			await loadTodos();
		});

		item.querySelector(".delete-btn")!.addEventListener("click", async () => {
			await run("DELETE FROM todos WHERE id = ?", [id]);
			await loadTodos();
		});
	});
}

async function updateStats() {
	const stats = { total: todos.length, completed: todos.filter(t => t.completed).length };
	const active = stats.total - stats.completed;
	statsDiv.textContent = `${active} item${active !== 1 ? "s" : ""} left, ${stats.completed} completed`;
}

function escapeHtml(str: string): string {
	const div = document.createElement("div");
	div.textContent = str;
	return div.innerHTML;
}

// Add todo
async function addTodo() {
	const title = todoInput.value.trim();
	if (!title) return;
	await run("INSERT INTO todos(title) VALUES (?)", [title]);
	todoInput.value = "";
	await loadTodos();
}

addBtn.addEventListener("click", addTodo);
todoInput.addEventListener("keydown", (e) => {
	if (e.key === "Enter") addTodo();
});

// Filters
filterBtns.forEach((btn) => {
	btn.addEventListener("click", () => {
		currentFilter = (btn as HTMLElement).dataset.filter!;
		filterBtns.forEach((b) => b.classList.remove("active"));
		btn.classList.add("active");
		renderTodos();
	});
});

// Clear completed
clearBtn.addEventListener("click", async () => {
	await run("DELETE FROM todos WHERE completed = 1");
	await loadTodos();
});

// Initial load
loadTodos();
