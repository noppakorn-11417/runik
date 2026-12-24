#+build !freestanding
package runik

import "base:runtime"
import "core:crypto/sha2"
import "core:encoding/hex"

// A handler uses core:math/rand as any Odin code does. Its generator is ChaCha8 of base:runtime, here and in
// the sandbox, and the framework gives it a seed of 32 bytes the first time that the handler wants a number:
//
//	a live turn   one from the machine, new for every request, so nobody can work out a number from outside
//	a story       one from its line: the time and the request. So it is the same every time, also when
//	              somebody adds a line above it
//	a record      the one that the app wrote into the line
//
// A handler that starts again gets the same seed again, and with it the same numbers.

// chance_in_turn is context.random_generator of a handler in this program.
@(private)
chance_in_turn :: proc(data: rawptr, mode: runtime.Random_Generator_Mode, p: []byte) {
	t := (^Turn)(data)
	if t.chance == nil {
		t.chance = new(runtime.Default_Random_State, t.memory)
		runtime.default_random_generator_proc(t.chance, .Reset, seed_of(t)[:])
	}
	runtime.default_random_generator_proc(t.chance, mode, p)
}

@(private)
seed_of :: proc(t: ^Turn) -> ^Seed {
	if t.seeded {
		return &t.seed
	}
	t.seeded = true
	if t.at == "" {
		runtime.rand_bytes(t.seed[:])
		return &t.seed
	}
	input, _ := to_json({t.input, request_type(t.route).id})
	now := t.now
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, ([^]byte)(&now)[:size_of(now)])
	for part in ([]string{t.route.pattern, input}) {
		sha2.update(&h, {'\t'})
		sha2.update(&h, transmute([]byte)part)
	}
	sha2.final(&h, t.seed[:])
	return &t.seed
}

// A line of a record has the seed of a turn that wanted a number in an eighth column, in hex.
@(private)
seed_text :: proc(seed: Seed) -> string {
	seed := seed
	return string(hex.encode(seed[:]))
}

@(private)
read_seed :: proc(text: string) -> (seed: Seed, ok: bool) {
	if len(text) != 2 * len(seed) {
		return
	}
	_ = hex.decode_into_buffer(transmute([]byte)text, seed[:]) or_return
	return seed, true
}
