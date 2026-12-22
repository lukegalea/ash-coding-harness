// Package ringbuf is a fixed-capacity FIFO buffer that overwrites its oldest value when full.
//
// It suits "last N events" logs: Push never blocks and never grows the buffer.
// A Ring is not safe for concurrent use.
package ringbuf
