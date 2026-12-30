/** A desktop test run by `hutch electrobun test <spec.ts>`. */
export interface DesktopTest {
	/** Exact native window title. */
	title: string;
	/** Wait for rendered text before sending any input. */
	readyText?: string;
	actions: Array<{
		/** Use one input per action. Points are fractions of the window bounds. */
		click?: string;
		doubleClick?: string;
		clickAt?: [number, number];
		move?: [number, number];
		key?: string;
		expectText?: string;
		absentText?: string;
		expectChange?: true;
		/** Substring of the combined stdout and stderr since launch. */
		expectOutput?: string;
	}>;
}
