# =============================================================================
# Negative binomial hurdle model with glmmTMB
#
# A hurdle model has two parts:
#   1. a binary part: is the count zero or positive?
#   2. a zero-truncated negative binomial (NB) for the positive counts
#
# In glmmTMB this is one model:
#   family    = truncated_nbinom2  -> zero-truncated NB for the positive counts
#   ziformula = ~ ...              -> logit model for P(y = 0), i.e. the hurdle
#
# NOTE: ziformula models the probability of a zero. A positive coefficient
#       there means MORE zeros (fewer positive counts).
# =============================================================================

# -----------------------------------------------------------------------------
# 0. Install environment
# -----------------------------------------------------------------------------

source("scripts/01-setup.R")
library(glmmTMB)
library(DHARMa)
library(tidyverse)

set.seed(2026)

# -----------------------------------------------------------------------------
# 1. Simulate data
# -----------------------------------------------------------------------------
n_site <- 30     # number of sites (random-intercept grouping)
n_per  <- 12     # observations per site
N      <- n_site * n_per

site_habitat <- sample(c("open", "bush"), n_site, replace = TRUE)

dat <- tibble(
  site    = factor(rep(seq_len(n_site), each = n_per)),
  habitat = factor(rep(site_habitat, each = n_per), levels = c("open", "bush")),
  rain    = rnorm(N)                     # standardised covariate
)

bush <- as.numeric(dat$habitat == "bush")

# True parameters
true_cond <- c("(Intercept)" = 1.0,  rain = 0.5,  habitatbush = -0.4)  # count part (log link)
true_zi   <- c("(Intercept)" = -0.5, rain = -0.8, habitatbush = -0.6)  # P(zero) (logit link)
true_size <- 1.5   # NB size (dispersion): Var = mu + mu^2 / size
sd_site   <- 0.4   # SD of the site random intercept on the count part

site_re <- rnorm(n_site, mean = 0, sd = sd_site)

mu <- exp(true_cond["(Intercept)"] +
          true_cond["rain"] * dat$rain +
          true_cond["habitatbush"] * bush +
          site_re[as.integer(dat$site)])

p_zero <- plogis(true_zi["(Intercept)"] +
                 true_zi["rain"] * dat$rain +
                 true_zi["habitatbush"] * bush)

# Zero-truncated NB draw: redraw until the value is > 0
draw_truncated_nb <- function(mu, size) {
  repeat {
    y <- rnbinom(1, mu = mu, size = size)
    if (y > 0) return(y)
  }
}

is_zero <- rbinom(N, size = 1, prob = p_zero) == 1   # structural zeros
dat$y   <- 0L
for (i in which(!is_zero)) {
  dat$y[i] <- draw_truncated_nb(mu[i], true_size)
}

cat("\nProportion of zeros:", round(mean(dat$y == 0), 3), "\n")
print(table(dat$y))

# -----------------------------------------------------------------------------
# 2. Fit the hurdle model, while removing the intercept, so that the coefficients for both habitats are calculated
# -----------------------------------------------------------------------------
m_hurdle <- glmmTMB(
  y ~ 0 + habitat + rain + habitat:rain + (1 | site), # count part: intercept and slope per habitat
  ziformula = ~ 0 + habitat + habitat:rain,   # hurdle part: intercept and slope per habitat
  family    = truncated_nbinom2,
  data      = dat
)
summary(m_hurdle)

# Use a joint likelihood-ratio test to ask whether the interaction habitat:rain improves the fit of either part of the hurdle model.
m_no_interaction <- glmmTMB(
  y ~ 0 + habitat + rain + (1 | site), # count part: intercept and slope per habitat
  ziformula = ~ 0 + habitat + habitat:rain,   # hurdle part: intercept and slope per habitat
  family    = truncated_nbinom2,
  data      = dat
)
anova(m_no_interaction, m_hurdle)
# model with the interaction is not significantly better 

# Use a joint likelihood-ratio test to ask whether habitat improves the fit of either part of the hurdle model.
m_no_habitat <- update(
  m_hurdle,
  y ~ rain + (1 | site),
  ziformula = ~ rain
)
anova(m_no_habitat, m_hurdle)
# the test gives insufficient evidence that habitat changes the probability of zero, the distribution of positive counts, or both.
# but if it would be significant: 

cat("\nConvergence code:", m_hurdle$fit$convergence,
    "| Hessian positive definite:", m_hurdle$sdr$pdHess, "\n")

# Estimates vs truth. The simulation uses the same rain slope for both habitats.
est_cond <- fixef(m_hurdle)$cond
est_zi   <- fixef(m_hurdle)$zi
true_cond_by_habitat <- c(
  habitatopen = unname(true_cond["(Intercept)"]),
  habitatbush = unname(true_cond["(Intercept)"] + true_cond["habitatbush"]),
  "habitatopen:rain" = unname(true_cond["rain"]),
  "habitatbush:rain" = unname(true_cond["rain"])
)
true_zi_by_habitat <- c(
  habitatopen = unname(true_zi["(Intercept)"]),
  habitatbush = unname(true_zi["(Intercept)"] + true_zi["habitatbush"]),
  "habitatopen:rain" = unname(true_zi["rain"]),
  "habitatbush:rain" = unname(true_zi["rain"])
)

comparison <- bind_rows(
  tibble(component = "count (cond)", term = names(est_cond),
         true = true_cond_by_habitat[names(est_cond)], estimate = unname(est_cond)),
  tibble(component = "zero (zi)",    term = names(est_zi),
         true = true_zi_by_habitat[names(est_zi)], estimate = unname(est_zi))
) %>%
  mutate(bias = estimate - true)

print(comparison)

phi_hat <- sigma(m_hurdle)   # NB dispersion (size) parameter
cat("\nTrue NB size:", true_size, "| estimated NB size:", round(phi_hat, 3), "\n")

VarCorr(m_hurdle)

# -----------------------------------------------------------------------------
# 3. Predictions (population level: random effects set to zero)
# -----------------------------------------------------------------------------
z <- qnorm(0.975)

newdat <- expand_grid(
  rain    = seq(min(dat$rain), max(dat$rain), length.out = 100),
  habitat = factor(levels(dat$habitat), levels = levels(dat$habitat))
)
newdat$site <- factor(NA_character_, levels = levels(dat$site))

pred_cond <- predict(m_hurdle, newdata = newdat, type = "conditional",
                     se.fit = TRUE, re.form = NA)
pred_zi <- predict(m_hurdle, newdata = newdat, type = "zlink",
                   se.fit = TRUE, re.form = NA)

# Delta-method intervals on the log scale of the truncation-adjusted mean.
log_mu_pos <- log(pred_cond$fit)
log_mu_pos_se <- pred_cond$se.fit / pred_cond$fit

pred <- newdat %>%
  mutate(
    presence    = plogis(-pred_zi$fit),                          # P(y > 0)
    presence_lo = plogis(-(pred_zi$fit + z * pred_zi$se.fit)),
    presence_hi = plogis(-(pred_zi$fit - z * pred_zi$se.fit)),
    mu_pos      = pred_cond$fit,                                # E[y | y > 0]
    mu_pos_lo   = pmax(1, exp(log_mu_pos - z * log_mu_pos_se)),
    mu_pos_hi   = exp(log_mu_pos + z * log_mu_pos_se),
    expected    = presence * mu_pos                            # E[y] overall
  )

# -----------------------------------------------------------------------------
# 4. Plot as one curve per habitat across the pooled rainfall range, with the site random effect set to zero.
# -----------------------------------------------------------------------------
panel_lev <- c("A. P(count > 0)",
               "B. Mean count given count > 0",
               "C. Expected count (hurdle model)")

pred_long <- bind_rows(
  pred %>% transmute(rain, habitat, panel = panel_lev[1], value = presence,
                     lo = presence_lo, hi = presence_hi),
  pred %>% transmute(rain, habitat, panel = panel_lev[2], value = mu_pos,
                     lo = mu_pos_lo, hi = mu_pos_hi),
  pred %>% transmute(rain, habitat, panel = panel_lev[3], value = expected,
                     lo = NA_real_, hi = NA_real_)
) %>%
  mutate(panel = factor(panel, levels = panel_lev))

obs <- dat %>%
  transmute(rain, habitat,
            panel = factor(panel_lev[3], levels = panel_lev),
            value = y)

p <- ggplot(pred_long, aes(x = rain, colour = habitat, fill = habitat)) +
  geom_ribbon(aes(ymin = lo, ymax = hi), alpha = 0.2, colour = NA, na.rm = TRUE) +
  geom_line(aes(y = value), linewidth = 1) +
  geom_point(data = obs, aes(x = rain, y = value, colour = habitat),
             alpha = 0.3, size = 1, inherit.aes = FALSE) +
  facet_wrap(~ panel, nrow = 1, scales = "free_y") +
  scale_colour_manual(values = c(open = "#D55E00", bush = "#009E73")) +
  scale_fill_manual(values   = c(open = "#D55E00", bush = "#009E73")) +
  labs(
    title    = "Negative binomial hurdle model (glmmTMB): predicted responses",
    subtitle = "Lines: population-level predictions; ribbons: 95% CI; points: simulated counts (panel C)",
    x = "Rainfall (standardised)", y = NULL,
    colour = "Habitat", fill = "Habitat"
  ) +
  theme_bw(base_size = 12) +
  theme(legend.position = "bottom",
        strip.background = element_rect(fill = "grey95"))

print(p)
ggsave("hurdle_nb_predictions.png", p, width = 11, height = 4.5, dpi = 300)

# -----------------------------------------------------------------------------
# 5. Residual diagnostics (optional, needs DHARMa)
# -----------------------------------------------------------------------------
if (requireNamespace("DHARMa", quietly = TRUE)) {
  sim_res <- DHARMa::simulateResiduals(m_hurdle, n = 500, plot = FALSE)
  plot(sim_res)
}

sim_res <- DHARMa::simulateResiduals(m_hurdle, n = 500, plot = FALSE)
plot(sim_res)

# Save the fitted model
saveRDS(m_hurdle, "hurdle_nb_glmmtmb.rds")
