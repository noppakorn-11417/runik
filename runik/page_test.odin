#+build !freestanding
package runik

import "core:fmt"
import "core:math/rand"
import "core:strings"
import "core:testing"

@(private = "file")
State :: enum {open, paid}
@(private = "file")
Line :: struct {item: string, count: int, note: Maybe(string)}
@(private = "file")
Rating :: struct {score: int}
@(private = "file")
Order :: struct {id: Id, title: string, state: State, placed: Time, sent: bool, price: f64, lines: []Line, tags: []string, rating: Rating, customer: Maybe(Rating), post_code: string `json:"postCode"`, best: Maybe([]Line)}

@(private = "file")
shown :: proc(html: string, order: Order) -> string {
	order := order
	page, line, problem := read_page(html, type_info_of(Order))
	if problem != "" {
		return fmt.aprintf("%d: %s", line, problem)
	}
	b := strings.builder_make()
	if problem = write_page(&b, page, &order); problem != "" {
		return problem
	}
	return strings.to_string(b)
}

@(test)
an_answer_goes_into_its_page :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	order := Order {
		id = 7,
		title = `<b>Milk & "eggs"</b>`,
		state = .paid,
		placed = 1_798_000_000_000_000,
		price = 1.5,
		lines = {{"milk", 2, "cold"}, {"<eggs>", 12, nil}},
		tags = {"a/b?c", "ไข่"},
		rating = {4},
		customer = Rating{9},
		post_code = "10110",
	}
	for c in ([][2]string {
			{"<h1>{{title}}</h1>", "<h1>&lt;b&gt;Milk &amp; &quot;eggs&quot;&lt;/b&gt;</h1>"},
			{"{{id}} {{state}} {{placed}} {{sent}} {{price}} {{postCode}} {{ rating.score }}", "7 paid 2026-12-23T04:26:40.000Z false 1.5 10110 4"},
			// A tag that is alone on its line takes the line with it.
			{"<ul>\n  {{#lines}}\n  <li>{{item}}</li>\n  {{/lines}}\n</ul>\n", "<ul>\n  <li>milk</li>\n  <li>&lt;eggs&gt;</li>\n</ul>\n"},
			{"{{! of the author }}\n<p>\n", "<p>\n"},
			{"a {{! in a line }}b", "a b"},
			// What a row does not have comes from around it.
			{"{{#lines}}{{id}}{{item}}{{#note}}({{.}}){{/note}}{{^note}}-{{/note}} {{/lines}}", "7milk(cold) 7&lt;eggs&gt;- "},
			{"{{#sent}}sent{{/sent}}{{^sent}}not sent{{/sent}}", "not sent"},
			{"{{#best}}x{{/best}}{{^best}}none{{/best}}", "none"},
			{"{{#customer}}{{score}}{{/customer}}{{#rating}}{{score}}{{/rating}}", "94"},
			{"{{#title}}{{id}}{{/title}}", "7"},
			// In an attribute, and in an address.
			{`<a class="tag {{state}}" title='{{title}}'>`, `<a class="tag paid" title='&lt;b&gt;Milk &amp; &quot;eggs&quot;&lt;/b&gt;'>`},
			{`{{#tags}}<a href="/tags/{{.}}">{{.}}</a>{{/tags}}`, `<a href="/tags/a%2Fb%3Fc">a/b?c</a><a href="/tags/%E0%B9%84%E0%B8%82%E0%B9%88">ไข่</a>`},
			{`<img src="{{id}}.png" alt="{{state}}">`, `<img src="7.png" alt="paid">`},
			{`<a href="mailto:{{postCode}}"><a HREF = "https://{{postCode}}/">`, `<a href="mailto:10110"><a HREF = "https://10110/">`},
			{`<input {{#sent}}checked{{/sent}}{{^sent}}disabled{{/sent}}>`, `<input disabled>`},
			{`<input {{#sent}}checked{{/sent}} name="{{state}}" {{^sent}}title="{{id}}"{{/sent}}>`, `<input  name="paid" title="7">`},
			{`<input checked{{^sent}} title="{{id}}"{{/sent}}>`, `<input checked title="7">`},
			{`{{^sent}}<input type="checkbox">{{/sent}}{{title}}`, `<input type="checkbox">&lt;b&gt;Milk &amp; &quot;eggs&quot;&lt;/b&gt;`},
			{`<a {{#sent}}data-{{/sent}}href="/x">{{id}}</a>`, `<a href="/x">7</a>`},
			{`<a href="{{#sent}}https://here{{/sent}}/tags/{{postCode}}">`, `<a href="/tags/10110">`},
			{`<title>{{id}} < 8</title><TEXTAREA name="t">{{title}}</textarea>{{id}}`, `<title>7 < 8</title><TEXTAREA name="t">&lt;b&gt;Milk &amp; &quot;eggs&quot;&lt;/b&gt;</textarea>7`},
			{`<!DOCTYPE html><!--><p>{{id}}</p><!-- a --!>{{id}}<!-- <script> -->{{id}}`, `<!DOCTYPE html><!--><p>7</p><!-- a --!>7<!-- <script> -->7`},
			{`<script>let a = "</scripty>"</script >{{id}}<style>p {}</style>{{id}}`, `<script>let a = "</scripty>"</script >7<style>p {}</style>7`},
			{`<p class="a{{#sent}} sent{{/sent}}">1 < {{id}}</p><script>let a = 1 < 2</script>{{id}}<!-- a < b --> {{id}}`, `<p class="a">1 < 7</p><script>let a = 1 < 2</script>7<!-- a < b --> 7`},
		}) {
		testing.expect_value(t, shown(c[0], order), c[1])
	}
}

@(test)
a_page_that_cannot_be_right_is_refused :: proc(t: ^testing.T) {
	SPLIT :: "1: the name of this attribute is not the same every time, because a section begins or ends in it: write each name whole"
	ENDS :: "1: the HTML of sent, from line 1 to here, has to end where it began: whole tags, or a part of one attribute"
	CODE :: `1: a value in a script or a style could become code: put it into an attribute, as in data-id="{{id}}"`
	context.allocator = context.temp_allocator
	for c in ([][2]string {
			// Names.
			{"\n\n{{titel}}", "3: Order has no field titel"},
			{"{{! two\nlines }}\n{{#sent}}\n{{/sent}}\n{{titel}}", "5: Order has no field titel"},
			{"{{#lines}}\n\n{{amount}}{{/lines}}", "3: Line has no field amount"},
			{"{{rating.stars}}", "1: Rating has no field stars"},
			{"{{customer.score}}", "1: customer may be missing: write {{#customer}} ... {{/customer}} around its fields"},
			{"{{lines}}", "1: lines is a list: write {{#lines}} ... {{/lines}} for each of its rows"},
			{"{{rating}}", "1: rating has more than one value: name one of its fields, as in {{rating.id}}"},
			{"{{post_code}}", "1: Order has no field post_code"},
			// Tags.
			{"a\n{{title", "2: a {{ has no }}"},
			{"{{#lines}}\n{{#tags}}\n{{/lines}}", "3: {{/lines}} comes before the end of {{#tags}}, from line 2"},
			{"{{/lines}}", "1: {{/lines}} closes nothing"},
			{"\n{{#lines}}", "2: {{#lines}} has no {{/lines}}"},
			{"{{{title}}}", "1: every value is escaped: write {{title}}"},
			{"{{&title}}", "1: every value is escaped: write {{title}}"},
			{"{{>head}}", "1: {{>head}} is a part of Mustache that is not here yet"},
			// Places where escaping does not help.
			{"<script>\nlet a = '{{title}}'</script>", `2: a value in a script or a style could become code: put it into an attribute, as in data-id="{{id}}"`},
			{"<STYLE>p {color: {{title}}}</STYLE>", `1: a value in a script or a style could become code: put it into an attribute, as in data-id="{{id}}"`},
			{`<a onclick="go('{{title}}')">`, `1: onclick holds code, and a value there could become a part of it: put it into another attribute, as in data-id="{{id}}"`},
			{`<a {{title}}>`, `1: a value in a tag needs quotes around it, as in class="{{state}}"`},
			{`<a class={{title}}>`, `1: a value in a tag needs quotes around it, as in class="{{state}}"`},
			{`<{{title}}>`, `1: a value in a tag needs quotes around it, as in class="{{state}}"`},
			{`<!-- {{title}} -->`, "1: a remark of HTML goes to every client: write {{! ... }}, or no value in it"},
			{`<a href="{{title}}">`, `1: a text may not be the beginning of href, because it could be "javascript:...": write what comes before it, as in href="/notes/{{id}}"`},
			{`<a href="{{#sent}}/a/{{/sent}}{{title}}">`, `1: a text may not be the beginning of href, because it could be "javascript:...": write what comes before it, as in href="/notes/{{id}}"`},
			{`<a href="javascript:go('/{{title}}')">`, `1: a text may not be the beginning of href, because it could be "javascript:...": write what comes before it, as in href="/notes/{{id}}"`},
			// HTML that is not whole.
			{`{{#sent}}<p class="{{/sent}}{{title}}">`, "1: the HTML of sent, from line 1 to here, has to end where it began: whole tags, or a part of one attribute"},
			{"<p", "1: the page ends inside of a tag"},
			{`<{{#sent}}b{{/sent}}>`, "1: a section cannot be in the name of a tag"},
			{`<option{{#sent}} selected{{/sent}}>`, "1: a section cannot begin in the name of a tag: write a space before {{#sent}}"},
			// A value would be at one place with the section, and at another one without it.
			{`<a on{{#sent}} {{/sent}}click="{{title}}">`, SPLIT},
			{`<a onclick {{#sent}}title {{/sent}}="{{title}}">`, SPLIT},
			{`<a {{#sent}}title {{/sent}}="{{title}}">`, SPLIT},
			{`<a title {{#sent}}x="1"{{/sent}}="{{title}}">`, SPLIT},
			{`<a onclick="{{#sent}}" title="{{/sent}}{{title}}">`, ENDS},
			{`<a onclick={{#sent}}"x" title={{/sent}}"{{title}}">`, ENDS},
			{`<a title {{#tags}}="{{.}}" onclick {{/tags}}>`, "1: the HTML of tags, from line 1 to here, has to end where it began: whole tags, or a part of one attribute"},
			{`<script>{{#sent}}</script><style>{{/sent}}</style>{{title}}</script>`, ENDS},
			{`<script {{#sent}}></script><a {{/sent}}>{{title}}</script>`, ENDS},
			{`<a href="{{#sent}}javascript:{{/sent}}/x/{{title}}">`, `1: a text may not be the beginning of href, because it could be "javascript:...": write what comes before it, as in href="/notes/{{id}}"`},
			// What a browser takes for the end of something, or not.
			{`<!--><script>-->{{title}}</script>`, CODE},
			{`<!-- a --!><script>{{title}}</script>`, CODE},
			{`<script></scripty>{{title}}</script>`, CODE},
			{"<script>\n<!--<script></script>{{title}}</script>", "2: a script with <!-- in it can end somewhere else than it seems: leave the <!-- out"},
			{`<textarea><a title="</textarea><script>">{{title}}`, "1: only text can be inside of <textarea>: write &lt; for a <"},
			{`<iframe>{{title}}</iframe>`, "1: no browser shows what is inside of <iframe>: put the value somewhere else"},
			{`<a {{#sent}}on{{/sent}}click="{{title}}">`, "1: the name of this attribute is not the same every time, because a section begins or ends in it: write each name whole"},
			{`<a {{#sent}}data-{{/sent}}onclick="{{title}}">`, "1: the name of this attribute is not the same every time, because a section begins or ends in it: write each name whole"},
		}) {
		testing.expect_value(t, shown(c[0], {title = "x"}), c[1])
	}
	deep := strings.builder_make()
	for _ in 0 ..< 9 {
		strings.write_string(&deep, "{{#rating}}")
	}
	testing.expect_value(t, shown(strings.to_string(deep), {}), "1: more than 8 sections are inside of each other")
	testing.expect_value(t, shown("{{title}}", {title = "\xff"}), "its page holds " + UNWRITABLE)
	testing.expect_value(t, shown("{{title}}", {title = "a\x00"}), "its page holds " + UNWRITABLE)
}

// It looks at sixteen bytes at a time, so a character has to be found wherever it is among them.
@(test)
every_character_is_escaped_wherever_it_is :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	plainly :: proc(text: string) -> string {
		b := strings.builder_make()
		for r in text {
			switch r {
			case '<': strings.write_string(&b, "&lt;")
			case '>': strings.write_string(&b, "&gt;")
			case '&': strings.write_string(&b, "&amp;")
			case '"': strings.write_string(&b, "&quot;")
			case '\'': strings.write_string(&b, "&#39;")
			case: strings.write_rune(&b, r)
			}
		}
		return strings.to_string(b)
	}
	some := []rune{'a', 'b', ' ', '<', '>', '&', '"', '\'', 'ไ', '—', '😀'}
	for _ in 0 ..< 20_000 {
		text := strings.builder_make()
		for _ in 0 ..< rand.int_max(60) {
			strings.write_rune(&text, 'a' if rand.int_max(4) > 0 else rand.choice(some))
		}
		b := strings.builder_make()
		if ok := write_escaped(&b, strings.to_string(text)); !ok || strings.to_string(b) != plainly(strings.to_string(text)) {
			testing.expectf(t, false, "%q became %q", strings.to_string(text), strings.to_string(b))
			return
		}
	}
}

// A zero and a part of a character are not a text, wherever they are.
@(test)
what_is_not_a_text_is_found_wherever_it_is :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for wrong in ([]string{"\x00", "\x80", "\xe0\xb8", "\xf0\x9f\x98"}) {
		for around in ([]string{"", "—", "&"}) {
			for before in 0 ..< 40 {
				for behind in 0 ..< 40 {
					text := strings.concatenate({around, strings.repeat("a", before), wrong, strings.repeat("b", behind), around})
					b := strings.builder_make()
					if write_escaped(&b, text) {
						testing.expectf(t, false, "%q became %q", text, strings.to_string(b))
						return
					}
				}
			}
		}
	}
}
