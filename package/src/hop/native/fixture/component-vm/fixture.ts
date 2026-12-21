let line: string = ""
export function store(s:string): void { line = s }
export function fetch(): string { return line }
export function geometry(a:i32,b:i32,c:i32,d:i32,e:i32,f:i32,g:i32,h:i32,i:i32,j:i32):void {
 line = [a,b,c,d,e,f,g,h,i,j].join(".")
}
export function trap(msg:string):void { abort(msg,"☑",14,15) }
