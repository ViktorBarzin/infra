// The shop's payout Email Worker (payout-email.tf): Cloudflare Email Routing
// hands it every message sent to payouts@tatkovagradina.com.
//
// Speedy's daily "СПИДИ Парични Преводи" email reaches that address because
// the shop's Gmail forwards it there. The Worker posts such a message, raw,
// to the shop (POST /api/payouts/speedy-email, bearer PAYOUT_EMAIL_TOKEN),
// which reads it and marks the paid orders (viktor/tatkovagradina spec 006,
// payouts.email-*). The shop checks the sender, the contract and the totals
// again; this Worker only keeps everything else away from it.
//
// - From infonp@speedy.bg, forwarded by the shop's Gmail, naming contract
//   508253: posted to the shop. Any answer but a 2xx throws, so Email
//   Routing answers the sending server with a temporary error and Gmail
//   tries again later (the shop marks nothing twice).
// - From infonp@speedy.bg, forwarded by the shop's Gmail, without the
//   contract: dropped. Gmail keeps its own copy, and sending it back to
//   Gmail would loop through the forwarding filter.
// - Claiming infonp@speedy.bg but not forwarded by the shop's Gmail:
//   rejected. (Email Routing already refuses mail that fails speedy.bg's
//   DMARC policy, which is quarantine.)
// - Anything else, such as Gmail's forwarding confirmation: forwarded to
//   the shop's Gmail, a verified Email Routing destination.
//
// Bindings: SHOP_URL (plain text), PAYOUT_EMAIL_TOKEN and SHOP_GMAIL
// (secret text, from Vault secret/ivanpetrov/tatkovagradina/app).

export const SPEEDY_SENDER = "infonp@speedy.bg";
export const CONTRACT = "508253";

/** The bare address of a From header, lower case, or null. */
export function addressOf(value) {
	if (typeof value !== "string") return null;
	const angle = /<([^<>\s]+@[^<>\s]+)>\s*$/.exec(value);
	const bare = angle?.[1] ?? /^\s*([^\s<>"]+@[^\s<>"]+)\s*$/.exec(value)?.[1];
	return bare === undefined ? null : bare.toLowerCase();
}

/**
 * Gmail's auto-forward keeps a bounce address of the form
 * <user>+caf_=<recipient with = for @>@gmail.com on the envelope.
 */
export function forwardedBy(envelopeFrom, gmail) {
	const from = String(envelopeFrom ?? "").toLowerCase();
	const [user, domain] = String(gmail ?? "").toLowerCase().split("@");
	if (!user || !domain) return false;
	return from.startsWith(`${user}+caf_=`) && from.endsWith(`@${domain}`);
}

/** Whether the raw message names the contract (subject, file name or body). */
export function namesContract(raw) {
	const text = new TextDecoder("latin1").decode(raw);
	return new RegExp(`(^|\\D)${CONTRACT}(\\D|$)`).test(text);
}

export async function handle(message, env, fetcher = fetch) {
	const speedy = addressOf(message.headers.get("from")) === SPEEDY_SENDER;
	if (!speedy) {
		await message.forward(env.SHOP_GMAIL);
		return "forwarded";
	}
	if (!forwardedBy(message.from, env.SHOP_GMAIL)) {
		message.setReject("Not accepted at this address");
		return "rejected";
	}
	const raw = new Uint8Array(await new Response(message.raw).arrayBuffer());
	if (!namesContract(raw)) return "dropped";
	const answer = await fetcher(env.SHOP_URL, {
		method: "POST",
		headers: {
			authorization: `Bearer ${env.PAYOUT_EMAIL_TOKEN}`,
			"content-type": "message/rfc822",
		},
		body: raw,
	});
	if (!answer.ok) throw new Error(`the shop answered ${answer.status}`);
	return "posted";
}

export default {
	async email(message, env) {
		await handle(message, env);
	},
};
