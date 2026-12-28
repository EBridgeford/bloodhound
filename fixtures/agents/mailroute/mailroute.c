/* mailroute: assigns a delivery queue to each message from a list of address rules. */
#include <ctype.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define NRULES 360
#define NMESSAGES 700000
#define NQUEUES 12
#define FIELD 64

struct rule {
    char user[FIELD];
    char domain[FIELD];
    char user_key[FIELD];
    char domain_key[FIELD];
    int queue;
    int priority;
    unsigned long hits;
};

struct message {
    char address[2 * FIELD];
    char subject[FIELD];
    uint32_t size;
};

struct address {
    char user[FIELD];
    char domain[FIELD];
};

struct queue_stats {
    unsigned long messages;
    unsigned long bytes;
    unsigned long urgent;
    uint32_t digest;
};

static const char *users[] = {"sales", "Support", "billing", "OPS", "press", "Jobs", "info", "admin",
                              "Legal", "travel", "orders", "security", "noreply", "Events", "hr", "Team"};
static const char *domains[] = {"example.org", "Example.net", "mail.test", "corp.invalid", "shop.example",
                                "Lab.test", "north.example", "south.example", "files.invalid", "news.test"};
static const char *words[] = {"invoice", "meeting", "urgent", "report", "offer", "ticket", "schedule",
                              "question", "update", "receipt", "minutes", "draft"};

static uint64_t rng_state = 0x243f6a8885a308d3ULL;

static uint32_t next_random(void)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return (uint32_t)(rng_state >> 16);
}

#define PICK(table) (table[next_random() % (sizeof table / sizeof table[0])])

__attribute__((noinline)) static void fold_bytes(char *out, const char *in, size_t cap)
{
    size_t i = 0;
    for (; in[i] && i + 1 < cap; i++)
        out[i] = (char)tolower((unsigned char)in[i]);
    out[i] = '\0';
}

/* '*' matches any run of characters, '?' one character. */
__attribute__((noinline)) static int glob_match(const char *pattern, const char *text)
{
    const char *star = NULL, *resume = NULL;
    while (*text) {
        if (*pattern == '*') {
            star = pattern++;
            resume = text;
        } else if (*pattern == '?' || *pattern == *text) {
            pattern++;
            text++;
        } else if (star) {
            pattern = star + 1;
            text = ++resume;
        } else {
            return 0;
        }
    }
    while (*pattern == '*')
        pattern++;
    return *pattern == '\0';
}

static void make_rule(struct rule *r, int index)
{
    if (index % 7 == 0)
        snprintf(r->user, FIELD, "%s*", PICK(users));
    else if (index % 5 == 0)
        snprintf(r->user, FIELD, "*.%s", PICK(users));
    else
        snprintf(r->user, FIELD, "%s.%u", PICK(users), next_random() % 60);
    if (index % 11 == 0)
        snprintf(r->domain, FIELD, "*.%s", PICK(domains));
    else
        snprintf(r->domain, FIELD, "%s", PICK(domains));
    r->queue = (int)(next_random() % (NQUEUES - 1));
    r->priority = (int)(next_random() % 100);
    r->hits = 0;
}

static void compile_rule(struct rule *r)
{
    fold_bytes(r->user_key, r->user, FIELD);
    fold_bytes(r->domain_key, r->domain, FIELD);
}

static int by_priority(const void *a, const void *b)
{
    const struct rule *x = a, *y = b;
    if (x->priority != y->priority)
        return y->priority - x->priority;
    return strcmp(x->user, y->user);
}

static void load_rules(struct rule *rules, int n)
{
    for (int i = 0; i < n; i++)
        make_rule(&rules[i], i);
    qsort(rules, (size_t)n, sizeof *rules, by_priority);
    for (int i = 0; i < n; i++)
        compile_rule(&rules[i]);
}

static void make_message(struct message *m)
{
    const char *prefix = next_random() % 9 == 0 ? "a." : "";
    snprintf(m->address, sizeof m->address, "%s%s.%u@%s", prefix, PICK(users), next_random() % 80,
             PICK(domains));
    snprintf(m->subject, sizeof m->subject, "%s %s #%u", PICK(words), PICK(words), next_random() % 10000);
    m->size = 200 + next_random() % 60000;
}

static int split_address(const char *text, struct address *out)
{
    char folded[2 * FIELD];
    fold_bytes(folded, text, sizeof folded);
    char *at = strchr(folded, '@');
    if (!at || at == folded || !at[1])
        return -1;
    *at = '\0';
    snprintf(out->user, FIELD, "%.*s", FIELD - 1, folded);
    snprintf(out->domain, FIELD, "%.*s", FIELD - 1, at + 1);
    return 0;
}

__attribute__((noinline)) static int rule_applies(const struct rule *r, const struct address *a)
{
#ifdef ALT
    char domain[FIELD], user[FIELD];
    fold_bytes(domain, r->domain, FIELD);
    fold_bytes(user, r->user, FIELD);
    return glob_match(domain, a->domain) && glob_match(user, a->user);
#else
    return glob_match(r->domain_key, a->domain) && glob_match(r->user_key, a->user);
#endif
}

static int route(struct rule *rules, int n, const struct address *a)
{
    for (int i = 0; i < n; i++) {
        if (rule_applies(&rules[i], a)) {
            rules[i].hits++;
            return rules[i].queue;
        }
    }
    return NQUEUES - 1;
}

static uint32_t mix_subject(uint32_t h, const char *s)
{
    for (; *s; s++)
        h = (h ^ (unsigned char)*s) * 16777619u;
    return h;
}

static void deliver(struct queue_stats *q, const struct message *m)
{
    q->messages++;
    q->bytes += m->size;
    if (strstr(m->subject, "urgent"))
        q->urgent++;
    q->digest = mix_subject(q->digest, m->subject);
}

/* A rule is shadowed when an earlier one is written exactly the same way. */
static int count_shadowed(const struct rule *rules, int n)
{
    int shadowed = 0;
    for (int i = 1; i < n; i++) {
        for (int j = 0; j < i; j++) {
            if (strcmp(rules[i].user_key, rules[j].user_key) == 0 &&
                strcmp(rules[i].domain_key, rules[j].domain_key) == 0) {
                shadowed++;
                break;
            }
        }
    }
    return shadowed;
}

static int check_rules(const struct rule *rules, int n)
{
    for (int i = 0; i < n; i++) {
        const struct rule *r = &rules[i];
        if (!r->user_key[0] || !r->domain_key[0])
            return -1;
        if (r->queue < 0 || r->queue >= NQUEUES || r->priority < 0)
            return -1;
        if (i && r->priority > rules[i - 1].priority)
            return -1;
    }
    return 0;
}

static void report(const struct queue_stats *queues, const struct rule *rules, unsigned long rejected)
{
    for (int i = 0; i < NQUEUES; i++)
        printf("queue %2d messages=%lu bytes=%lu urgent=%lu digest=%08x\n", i, queues[i].messages,
               queues[i].bytes, queues[i].urgent, queues[i].digest);
    int unused = 0, best = 0;
    for (int i = 0; i < NRULES; i++) {
        if (rules[i].hits == 0)
            unused++;
        if (rules[i].hits > rules[best].hits)
            best = i;
    }
    printf("rules=%d unused=%d busiest=%s@%s rejected=%lu\n", NRULES, unused, rules[best].user,
           rules[best].domain, rejected);
}

int main(void)
{
    static struct rule rules[NRULES];
    struct queue_stats queues[NQUEUES];
    memset(queues, 0, sizeof queues);
    load_rules(rules, NRULES);
    if (check_rules(rules, NRULES) != 0) {
        fprintf(stderr, "bad rule table\n");
        return 1;
    }
    printf("shadowed=%d\n", count_shadowed(rules, NRULES));
    unsigned long rejected = 0;
    for (long i = 0; i < NMESSAGES; i++) {
        struct message m;
        struct address a;
        make_message(&m);
        if (split_address(m.address, &a) != 0) {
            rejected++;
            continue;
        }
        deliver(&queues[route(rules, NRULES, &a)], &m);
    }
    report(queues, rules, rejected);
    return 0;
}
