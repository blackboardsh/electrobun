import ElectrobunEvent from "./event";
import type { NotificationClick } from "../core/notificationOptions";

type MenuClickedData = { id?: number; action: string; data?: unknown };
type OpenUrlData = { url: string };

export default {
	applicationMenuClicked: (data: MenuClickedData) =>
		new ElectrobunEvent<MenuClickedData, { allow: boolean }>(
			"application-menu-clicked",
			data,
		),
	dockMenuClicked: (data: MenuClickedData) =>
		new ElectrobunEvent<MenuClickedData, void>("dock-menu-clicked", data),
	contextMenuClicked: (data: MenuClickedData) =>
		new ElectrobunEvent<MenuClickedData, { allow: boolean }>(
			"context-menu-clicked",
			data,
		),
	openUrl: (data: OpenUrlData) =>
		new ElectrobunEvent<OpenUrlData, void>("open-url", data),
	notificationClicked: (data: NotificationClick) =>
		new ElectrobunEvent<NotificationClick, void>("notification-clicked", data),
	reopen: (data: {}) => new ElectrobunEvent<{}, void>("reopen", data),
	beforeQuit: (data: {}) =>
		new ElectrobunEvent<{}, { allow: boolean }>("before-quit", data),
};
