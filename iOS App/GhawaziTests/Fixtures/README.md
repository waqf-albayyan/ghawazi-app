# Bank parser fixtures

Use a folder per bank. Include invented English and Arabic examples of supported debit, credit and balance formats, plus messages the template must decline. Specify the expected direction, currency and amount in minor units. For example, OMR 1.250 is 1250 baisa. See [the development guide](../../../DEVELOPMENT.md) for a walkthrough.

Create public fixtures from scratch and mark them `"synthetic": true`. Keep real messages, statements, forwarding addresses, screenshots and personal details out of contributions. A redacted bank message is still derived from real data.

`samples.json` contains baseline template cases and `format-samples.json` exercises additional SMS formats and sender routing. `email-samples.json` covers email input cases. Bank Nizwa's `credit-samples.json` also covers alerts without transaction dates. Synthetic fixtures verify parser behavior on declared examples. Field accuracy requires a separate evaluation.
