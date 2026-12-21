// Tests for payout-email.js, the shop's payout Email Worker (payout-email.tf).
// Run: bun test stacks/tatkovagradina/files/payout-email.test.js
import { describe, expect, test } from "bun:test";

import { addressOf, forwardedBy, handle, namesContract } from "./payout-email.js";

const ENV = {
	SHOP_URL: "https://shop.test/api/payouts/speedy-email",
	PAYOUT_EMAIL_TOKEN: "token",
	SHOP_GMAIL: "shop@gmail.com",
};
const GMAIL_FORWARD = "shop+caf_=payouts=tatkovagradina.com@gmail.com";
const RAW = "Subject: =?UTF-8?B?...?= 508253)\r\n\r\nbody";

function message({ from = "=?iso-8859-5?b?wb+4tLg=?= <infonp@speedy.bg>", envelope = GMAIL_FORWARD, raw = RAW } = {}) {
	const calls = { forward: [], reject: [] };
	return {
		calls,
		from: envelope,
		to: "payouts@tatkovagradina.com",
		headers: new Headers({ from }),
		raw: new Response(raw).body,
		forward: async (to) => calls.forward.push(to),
		setReject: (reason) => calls.reject.push(reason),
	};
}

function shop(status = 200) {
	const posts = [];
	return {
		posts,
		fetcher: async (url, init) => {
			posts.push({ url, init });
			return new Response("{}", { status });
		},
	};
}

describe("payout Email Worker", () => {
	test("Speedy's email forwarded by the shop's Gmail is posted raw with the token", async () => {
		const m = message();
		const s = shop();
		expect(await handle(m, ENV, s.fetcher)).toBe("posted");
		expect(s.posts).toHaveLength(1);
		expect(s.posts[0].url).toBe(ENV.SHOP_URL);
		expect(s.posts[0].init.headers.authorization).toBe("Bearer token");
		expect(new TextDecoder().decode(s.posts[0].init.body)).toBe(RAW);
		expect(m.calls).toEqual({ forward: [], reject: [] });
	});

	test("a failing shop makes the mail be tried again (the handler throws)", async () => {
		await expect(handle(message(), ENV, shop(503).fetcher)).rejects.toThrow("503");
	});

	test("mail claiming Speedy but not forwarded by the shop's Gmail is rejected", async () => {
		const m = message({ envelope: "bounce@speedy.bg" });
		const s = shop();
		expect(await handle(m, ENV, s.fetcher)).toBe("rejected");
		expect(m.calls.reject).toHaveLength(1);
		expect(s.posts).toEqual([]);
	});

	test("Speedy mail without the contract is dropped, not sent back to Gmail", async () => {
		const m = message({ raw: "Subject: other\r\n\r\nno contract here 5082531" });
		const s = shop();
		expect(await handle(m, ENV, s.fetcher)).toBe("dropped");
		expect(m.calls).toEqual({ forward: [], reject: [] });
		expect(s.posts).toEqual([]);
	});

	test("anything else, such as Gmail's confirmation, goes to the shop's Gmail", async () => {
		const m = message({ from: "Gmail Team <forwarding-noreply@google.com>", envelope: "x@google.com" });
		const s = shop();
		expect(await handle(m, ENV, s.fetcher)).toBe("forwarded");
		expect(m.calls.forward).toEqual(["shop@gmail.com"]);
		expect(s.posts).toEqual([]);
	});

	test("helpers", () => {
		expect(addressOf("=?x?b?y?= <InfoNP@Speedy.bg>")).toBe("infonp@speedy.bg");
		expect(addressOf("infonp@speedy.bg")).toBe("infonp@speedy.bg");
		expect(addressOf(null)).toBeNull();
		expect(forwardedBy(GMAIL_FORWARD, "shop@gmail.com")).toBe(true);
		expect(forwardedBy("other+caf_=x@gmail.com", "shop@gmail.com")).toBe(false);
		expect(forwardedBy("shop+caf_=x@gmail.com.evil", "shop@gmail.com")).toBe(false);
		expect(forwardedBy(GMAIL_FORWARD, undefined)).toBe(false);
		expect(namesContract(new TextEncoder().encode("MT_508253_2026"))).toBe(true);
		expect(namesContract(new TextEncoder().encode("15082530"))).toBe(false);
	});
});
