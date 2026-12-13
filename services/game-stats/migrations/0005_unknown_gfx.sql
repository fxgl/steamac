-- Match EFFECTIVE_GFX for grouping and recommendation queries. Keep the original reports.
DROP INDEX sessions_config;

CREATE INDEX sessions_config ON sessions(appid, mac_chip, mac_ram_gb, vm_driver, coalesce(gfx, CASE WHEN v = 1 AND vm_wmtr = 0 THEN 'vulkan' END), env);

DROP INDEX sessions_profile;

CREATE INDEX sessions_profile ON sessions(appid, vm_driver, coalesce(gfx, CASE WHEN v = 1 AND vm_wmtr = 0 THEN 'vulkan' END), env);

DROP INDEX ratings_config;

CREATE INDEX ratings_config ON ratings(appid, mac_chip, mac_ram_gb, vm_driver, coalesce(gfx, CASE WHEN v = 1 AND vm_wmtr = 0 THEN 'vulkan' END), env);

DROP INDEX ratings_profile;

CREATE INDEX ratings_profile ON ratings(appid, vm_driver, coalesce(gfx, CASE WHEN v = 1 AND vm_wmtr = 0 THEN 'vulkan' END), env);
