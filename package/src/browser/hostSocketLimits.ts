// Keep these wire limits aligned with the native core. The encrypted JSON
// envelope counts toward the payload limit; larger RPCs use the native bridge.
export const HOST_SOCKET_PAYLOAD_LIMIT = 32 * 1024 * 1024;
export const HOST_SOCKET_BACKPRESSURE_LIMIT = 64 * 1024 * 1024;

export function canQueueHostSocketPacket(bytes: number, bufferedBytes: number) {
	return bytes <= HOST_SOCKET_PAYLOAD_LIMIT &&
		bufferedBytes + bytes <= HOST_SOCKET_BACKPRESSURE_LIMIT;
}
