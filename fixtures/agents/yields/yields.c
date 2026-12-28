/* Prices a generated bond book and solves each bond's yield to maturity, day by day. */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

#define BONDS 6000
#define DAYS 740
#define SECTORS 8
#define MAX_STEPS 60

struct bond {
    int sector;
    int periods;
    double coupon;
    double face;
    double price;
};

struct summary {
    double yield_sum;
    double weighted;
    double value;
    int count;
};

static unsigned long long mix(unsigned long long x) {
    x ^= x >> 31;
    x *= 0x7fb5d329728ea185ULL;
    x ^= x >> 27;
    x *= 0x81dadef4bc2dd44dULL;
    return x ^ (x >> 33);
}

static double unit(unsigned long long h) {
    return (double)(h % 1000003ULL) / 1000003.0;
}

/* Value of the remaining payments at a given rate per period, and how it changes with the rate. */
__attribute__((noinline)) static double present_value(const struct bond *b, double rate, double *slope) {
    double discount = 1.0 / (1.0 + rate);
    double factor = 1.0;
    double value = 0.0, change = 0.0;
    for (int k = 1; k <= b->periods; k++) {
        factor *= discount;
        double pay = b->coupon;
        if (k == b->periods)
            pay += b->face;
        value += pay * factor;
        change -= k * pay * factor * discount;
    }
    *slope = change;
    return value;
}

/* Newton's method from the coupon rate. */
__attribute__((noinline)) static double solve_yield(const struct bond *b) {
    double rate = b->coupon / b->face;
    for (int step = 0; step < MAX_STEPS; step++) {
        double slope;
        double error = present_value(b, rate, &slope) - b->price;
#ifdef ALT
        double move = 0.5 * error / slope;
#else
        double move = error / slope;
#endif
        rate -= move;
        if (fabs(move) < 1e-10)
            break;
    }
    return rate;
}

static void make_book(struct bond *book) {
    for (int i = 0; i < BONDS; i++) {
        unsigned long long h = mix((unsigned long long)i + 3);
        struct bond *b = &book[i];
        b->sector = (int)(h % SECTORS);
        b->periods = 4 + (int)((h >> 8) % 57);
        b->face = 100.0;
        b->coupon = 0.5 + 3.0 * unit(h >> 16);
    }
}

/* The day's quote: the value at a market rate that drifts from day to day. */
static void quote_day(struct bond *book, int day) {
    for (int i = 0; i < BONDS; i++) {
        struct bond *b = &book[i];
        unsigned long long h = mix((unsigned long long)day << 32 | (unsigned)i);
        double market = 0.008 + 0.001 * b->sector + 0.02 * unit(h);
        double slope;
        b->price = present_value(b, market, &slope);
    }
}

static void add(struct summary *s, const struct bond *b, double yield) {
    s->yield_sum += yield;
    s->weighted += yield * b->price;
    s->value += b->price;
    s->count++;
}

static int by_yield(const void *x, const void *y) {
    double a = *(const double *)x, b = *(const double *)y;
    return (a > b) - (a < b);
}

static void print_day(int day, const struct summary *sectors, double *yields) {
    qsort(yields, BONDS, sizeof *yields, by_yield);
    printf("day %2d median=%.5f low=%.5f high=%.5f", day, yields[BONDS / 2], yields[0], yields[BONDS - 1]);
    double value = 0.0, weighted = 0.0;
    for (int s = 0; s < SECTORS; s++) {
        value += sectors[s].value;
        weighted += sectors[s].weighted;
    }
    printf(" value=%.1f weighted=%.6f\n", value, weighted / value);
}

static void print_sectors(const struct summary *sectors) {
    for (int s = 0; s < SECTORS; s++) {
        const struct summary *t = &sectors[s];
        printf("sector %d bonds=%d mean=%.6f value=%.1f\n", s, t->count, t->yield_sum / t->count, t->value);
    }
}

int main(void) {
    struct bond *book = malloc(BONDS * sizeof *book);
    double *yields = malloc(BONDS * sizeof *yields);
    if (!book || !yields) {
        fputs("out of memory\n", stderr);
        return 1;
    }
    make_book(book);
    struct summary last[SECTORS];
    for (int day = 0; day < DAYS; day++) {
        quote_day(book, day);
        struct summary sectors[SECTORS] = {0};
        for (int i = 0; i < BONDS; i++) {
            double y = solve_yield(&book[i]);
            yields[i] = y;
            add(&sectors[book[i].sector], &book[i], y);
        }
        if (day % 25 == 0)
            print_day(day, sectors, yields);
        for (int s = 0; s < SECTORS; s++)
            last[s] = sectors[s];
    }
    print_sectors(last);
    free(book);
    free(yields);
    return 0;
}
