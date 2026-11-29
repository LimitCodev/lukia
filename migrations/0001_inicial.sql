-- Un saludo pal Josué 
--ojo que andamos siguiendo el plan que mando josue por el pdf, por eso es un postgre
-- =====================================================================
-- LukIA · Base de datos (PostgreSQL / Neon) · compatible con SQLx
-- Uso:  sqlx migrate run   (guardar como migrations/0001_inicial.sql)
-- Convenciones:
--   * Dinero en CÉNTIMOS (BIGINT): S/ 8.50 = 850. Evita errores de decimales.
--   * Cuentas anónimas: sin correo ni contraseña, solo un token de dispositivo.
--   * Borrado lógico en movimientos (eliminado_en) para poder deshacer.
-- =====================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;  -- gen_random_uuid(), digest()

-- ---------- Tipos ----------
CREATE TYPE tipo_movimiento AS ENUM ('gasto', 'ingreso');

CREATE TYPE medio_pago AS ENUM (
    'efectivo', 'yape', 'plin', 'tarjeta_debito', 'tarjeta_credito', 'transferencia'
);

-- Cómo entró el registro (útil para medir qué tanto se usa la IA)
CREATE TYPE origen_registro AS ENUM ('manual', 'texto_ia', 'voz_ia', 'boleta', 'captura_yape');

CREATE TYPE direccion_deuda AS ENUM ('me_deben', 'debo');
CREATE TYPE estado_deuda    AS ENUM ('pendiente', 'pagada', 'perdonada');

CREATE TYPE momento_cuestionario AS ENUM ('inicial', 'final');

-- ---------- Utilidad: updated_at automático ----------
CREATE OR REPLACE FUNCTION set_actualizado_en() RETURNS trigger AS $$
BEGIN
    NEW.actualizado_en = now();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- ---------- Usuarios (anónimos) ----------
CREATE TABLE usuarios (
    id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    token_hash        bytea NOT NULL UNIQUE,          -- SHA-256 del token que guarda el celular
    apodo             text,                           -- opcional, para "Me debes"
    es_probador       boolean NOT NULL DEFAULT false, -- compañero de la prueba cerrada
    creado_en         timestamptz NOT NULL DEFAULT now(),
    actualizado_en    timestamptz NOT NULL DEFAULT now()
);
CREATE TRIGGER trg_usuarios_upd BEFORE UPDATE ON usuarios
    FOR EACH ROW EXECUTE FUNCTION set_actualizado_en();

-- ---------- Categorías ----------
-- usuario_id NULL = categoría del sistema (visible para todos)
CREATE TABLE categorias (
    id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    usuario_id  uuid REFERENCES usuarios(id) ON DELETE CASCADE,
    nombre      text NOT NULL,
    icono       text NOT NULL DEFAULT 'tag',
    color       text NOT NULL DEFAULT '#6366F1' CHECK (color ~ '^#[0-9A-Fa-f]{6}$'),
    tipo        tipo_movimiento NOT NULL DEFAULT 'gasto',
    creado_en   timestamptz NOT NULL DEFAULT now(),
    UNIQUE NULLS NOT DISTINCT (usuario_id, nombre, tipo)
);

INSERT INTO categorias (usuario_id, nombre, icono, color, tipo) VALUES
    (NULL, 'Comida',         'utensils',   '#F97316', 'gasto'),
    (NULL, 'Transporte',     'bus',        '#0EA5E9', 'gasto'),
    (NULL, 'Estudios',       'book-open',  '#6366F1', 'gasto'),
    (NULL, 'Salidas',        'party-popper','#EC4899','gasto'),
    (NULL, 'Compras',        'shopping-bag','#A855F7','gasto'),
    (NULL, 'Salud',          'heart-pulse','#EF4444', 'gasto'),
    (NULL, 'Servicios',      'wifi',       '#14B8A6', 'gasto'),
    (NULL, 'Suscripciones',  'repeat',     '#8B5CF6', 'gasto'),
    (NULL, 'Otros',          'ellipsis',   '#64748B', 'gasto'),
    (NULL, 'Propina / mesada','wallet',    '#22C55E', 'ingreso'),
    (NULL, 'Trabajo / freelance','briefcase','#16A34A','ingreso'),
    (NULL, 'Otros ingresos', 'plus-circle','#4ADE80', 'ingreso');

-- ---------- Movimientos (gastos e ingresos) ----------
CREATE TABLE movimientos (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    usuario_id      uuid NOT NULL REFERENCES usuarios(id) ON DELETE CASCADE,
    tipo            tipo_movimiento NOT NULL,
    monto_centimos  bigint NOT NULL CHECK (monto_centimos > 0),
    categoria_id    uuid REFERENCES categorias(id) ON DELETE SET NULL,
    descripcion     text NOT NULL DEFAULT '',
    medio_pago      medio_pago NOT NULL DEFAULT 'efectivo',
    fecha           date NOT NULL DEFAULT current_date,
    origen          origen_registro NOT NULL DEFAULT 'manual',
    texto_original  text,                       -- lo que dijo/escribió: "gasté 8 lucas en menú"
    ia_confianza    numeric(3,2) CHECK (ia_confianza BETWEEN 0 AND 1),
    corregido_por_usuario boolean NOT NULL DEFAULT false, -- ¿el usuario editó lo que entendió la IA?
    eliminado_en    timestamptz,
    creado_en       timestamptz NOT NULL DEFAULT now(),
    actualizado_en  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_mov_usuario_fecha ON movimientos (usuario_id, fecha DESC) WHERE eliminado_en IS NULL;
CREATE INDEX idx_mov_usuario_cat   ON movimientos (usuario_id, categoria_id) WHERE eliminado_en IS NULL;
CREATE TRIGGER trg_mov_upd BEFORE UPDATE ON movimientos
    FOR EACH ROW EXECUTE FUNCTION set_actualizado_en();

-- ---------- Plata disponible del mes (base de "¿Me alcanza?") ----------
-- Saldo con el que arranca el mes. Los ingresos del mes se suman aparte (ingresos variables).
CREATE TABLE presupuestos_mensuales (
    usuario_id        uuid NOT NULL REFERENCES usuarios(id) ON DELETE CASCADE,
    mes               date NOT NULL CHECK (mes = date_trunc('month', mes)::date), -- siempre día 1
    saldo_inicial_centimos bigint NOT NULL DEFAULT 0 CHECK (saldo_inicial_centimos >= 0),
    meta_ahorro_centimos   bigint NOT NULL DEFAULT 0 CHECK (meta_ahorro_centimos >= 0),
    PRIMARY KEY (usuario_id, mes)
);

-- ---------- "Me debes": deudas entre amigos ----------
CREATE TABLE deudas (
    id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    usuario_id         uuid NOT NULL REFERENCES usuarios(id) ON DELETE CASCADE,
    contraparte        text NOT NULL,                 -- nombre del amigo
    direccion          direccion_deuda NOT NULL,
    monto_centimos     bigint NOT NULL CHECK (monto_centimos > 0),
    concepto           text NOT NULL DEFAULT '',
    fecha              date NOT NULL DEFAULT current_date,
    recordar_el        date,                          -- recordatorio amable
    estado             estado_deuda NOT NULL DEFAULT 'pendiente',
    creado_en          timestamptz NOT NULL DEFAULT now(),
    actualizado_en     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_deudas_usuario ON deudas (usuario_id, estado);
CREATE INDEX idx_deudas_recordar ON deudas (recordar_el) WHERE estado = 'pendiente';
CREATE TRIGGER trg_deudas_upd BEFORE UPDATE ON deudas
    FOR EACH ROW EXECUTE FUNCTION set_actualizado_en();

CREATE TABLE pagos_deuda (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    deuda_id        uuid NOT NULL REFERENCES deudas(id) ON DELETE CASCADE,
    monto_centimos  bigint NOT NULL CHECK (monto_centimos > 0),
    fecha           date NOT NULL DEFAULT current_date
);

-- Cierra la deuda sola cuando los pagos cubren el monto
CREATE OR REPLACE FUNCTION cerrar_deuda_si_pagada() RETURNS trigger AS $$
BEGIN
    UPDATE deudas d SET estado = 'pagada'
     WHERE d.id = NEW.deuda_id AND d.estado = 'pendiente'
       AND (SELECT COALESCE(sum(monto_centimos),0) FROM pagos_deuda WHERE deuda_id = d.id)
           >= d.monto_centimos;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;
CREATE TRIGGER trg_pago_cierra AFTER INSERT ON pagos_deuda
    FOR EACH ROW EXECUTE FUNCTION cerrar_deuda_si_pagada();

-- ---------- Límite diario de IA (protege el saldo de DeepSeek) ----------
CREATE TABLE uso_ia (
    usuario_id   uuid NOT NULL REFERENCES usuarios(id) ON DELETE CASCADE,
    fecha        date NOT NULL DEFAULT current_date,
    solicitudes  integer NOT NULL DEFAULT 0,
    tokens       integer NOT NULL DEFAULT 0,
    PRIMARY KEY (usuario_id, fecha)
);

-- Usar desde Rust: devuelve true si aún hay cupo y lo consume en una sola operación atómica.
CREATE OR REPLACE FUNCTION consumir_cupo_ia(p_usuario uuid, p_limite integer DEFAULT 30)
RETURNS boolean AS $$
DECLARE v_n integer;
BEGIN
    INSERT INTO uso_ia (usuario_id, fecha, solicitudes)
    VALUES (p_usuario, current_date, 1)
    ON CONFLICT (usuario_id, fecha)
    DO UPDATE SET solicitudes = uso_ia.solicitudes + 1
        WHERE uso_ia.solicitudes < p_limite
    RETURNING solicitudes INTO v_n;
    RETURN v_n IS NOT NULL;  -- NULL = se alcanzó el límite
END;
$$ LANGUAGE plpgsql;

-- ---------- Cuestionario (mismas 5 preguntas del artículo del profe) ----------
-- Escala Likert 1 = totalmente en desacuerdo ... 5 = totalmente de acuerdo
CREATE TABLE respuestas_cuestionario (
    id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    usuario_id           uuid NOT NULL REFERENCES usuarios(id) ON DELETE CASCADE,
    momento              momento_cuestionario NOT NULL DEFAULT 'final',
    facil_de_usar        smallint NOT NULL CHECK (facil_de_usar        BETWEEN 1 AND 5),
    funciones_intuitivas smallint NOT NULL CHECK (funciones_intuitivas BETWEEN 1 AND 5),
    util_para_finanzas   smallint NOT NULL CHECK (util_para_finanzas   BETWEEN 1 AND 5),
    diseno_organizado    smallint NOT NULL CHECK (diseno_organizado    BETWEEN 1 AND 5),
    diseno_atractivo     smallint NOT NULL CHECK (diseno_atractivo     BETWEEN 1 AND 5),
    comentario           text,
    creado_en            timestamptz NOT NULL DEFAULT now(),
    UNIQUE (usuario_id, momento)
);

-- Mini encuesta de inicio (contexto de los probadores)
CREATE TABLE encuesta_inicial (
    usuario_id             uuid PRIMARY KEY REFERENCES usuarios(id) ON DELETE CASCADE,
    ya_registra_gastos     boolean,
    como_registra          text,        -- cuaderno, Excel, app, nada...
    ingreso_mensual_rango  text,        -- rango, no el monto exacto
    creado_en              timestamptz NOT NULL DEFAULT now()
);

-- ---------- Calendario universitario (fase "Para después", ya dejamos la tabla) ----------
CREATE TABLE eventos_academicos (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    usuario_id      uuid NOT NULL REFERENCES usuarios(id) ON DELETE CASCADE,
    titulo          text NOT NULL,                 -- "Matrícula", "Exámenes finales"
    fecha           date NOT NULL,
    gasto_estimado_centimos bigint CHECK (gasto_estimado_centimos >= 0)
);
CREATE INDEX idx_eventos_usuario ON eventos_academicos (usuario_id, fecha);

-- =====================================================================
-- VISTAS Y FUNCIONES PARA REPORTES
-- =====================================================================

-- Gasto por categoría y mes (reportes y "Wrapped")
CREATE VIEW v_gasto_mensual_categoria AS
SELECT m.usuario_id,
       date_trunc('month', m.fecha)::date AS mes,
       COALESCE(c.nombre, 'Sin categoría') AS categoria,
       sum(m.monto_centimos)               AS total_centimos,
       count(*)                            AS n_movimientos
  FROM movimientos m
  LEFT JOIN categorias c ON c.id = m.categoria_id
 WHERE m.tipo = 'gasto' AND m.eliminado_en IS NULL
 GROUP BY 1, 2, 3;

-- Efectivo/débito vs. crédito (lo que el artículo del profe distingue)
CREATE VIEW v_gasto_mensual_medio AS
SELECT usuario_id,
       date_trunc('month', fecha)::date AS mes,
       (medio_pago = 'tarjeta_credito') AS es_credito,
       sum(monto_centimos) AS total_centimos
  FROM movimientos
 WHERE tipo = 'gasto' AND eliminado_en IS NULL
 GROUP BY 1, 2, 3;

-- Resumen del mes para el "Wrapped"
CREATE VIEW v_wrapped_mensual AS
WITH base AS (
    SELECT usuario_id, date_trunc('month', fecha)::date AS mes,
           tipo, monto_centimos, categoria_id
      FROM movimientos
     WHERE eliminado_en IS NULL
), por_categoria AS (
    SELECT b.usuario_id, b.mes, c.nombre,
           row_number() OVER (PARTITION BY b.usuario_id, b.mes
                              ORDER BY sum(b.monto_centimos) DESC) AS puesto
      FROM base b
      JOIN categorias c ON c.id = b.categoria_id
     WHERE b.tipo = 'gasto'
     GROUP BY b.usuario_id, b.mes, c.nombre
)
SELECT b.usuario_id,
       b.mes,
       sum(b.monto_centimos) FILTER (WHERE b.tipo = 'gasto')   AS gastado_centimos,
       sum(b.monto_centimos) FILTER (WHERE b.tipo = 'ingreso') AS ingresado_centimos,
       count(*) FILTER (WHERE b.tipo = 'gasto')                AS n_gastos,
       max(b.monto_centimos) FILTER (WHERE b.tipo = 'gasto')   AS gasto_mas_grande_centimos,
       (SELECT pc.nombre FROM por_categoria pc
         WHERE pc.usuario_id = b.usuario_id AND pc.mes = b.mes AND pc.puesto = 1) AS categoria_top
  FROM base b
 GROUP BY b.usuario_id, b.mes;

-- Saldo de deudas entre amigos
CREATE VIEW v_deudas_saldo AS
SELECT d.*,
       d.monto_centimos - COALESCE(p.pagado, 0) AS pendiente_centimos
  FROM deudas d
  LEFT JOIN (SELECT deuda_id, sum(monto_centimos) AS pagado FROM pagos_deuda GROUP BY 1) p
         ON p.deuda_id = d.id;

-- Comparación con el artículo del profe: % "de acuerdo" (4 o 5) por pregunta
CREATE VIEW v_resultados_vs_articulo AS
SELECT 'Fácil de usar'       AS pregunta, 81 AS articulo_pct,
       round(100.0 * avg((facil_de_usar >= 4)::int), 1)        AS lukia_pct FROM respuestas_cuestionario WHERE momento = 'final'
UNION ALL SELECT 'Funciones intuitivas', 81,
       round(100.0 * avg((funciones_intuitivas >= 4)::int), 1) FROM respuestas_cuestionario WHERE momento = 'final'
UNION ALL SELECT 'Útil para sus finanzas', 71,
       round(100.0 * avg((util_para_finanzas >= 4)::int), 1)   FROM respuestas_cuestionario WHERE momento = 'final'
UNION ALL SELECT 'Diseño organizado', 43,
       round(100.0 * avg((diseno_organizado >= 4)::int), 1)    FROM respuestas_cuestionario WHERE momento = 'final'
UNION ALL SELECT 'Diseño atractivo', 33,
       round(100.0 * avg((diseno_atractivo >= 4)::int), 1)     FROM respuestas_cuestionario WHERE momento = 'final';

-- "¿Me alcanza?": proyecta el día en que se acaba la plata del mes.
--   disponible = saldo inicial + ingresos del mes - gastos pagados con plata propia
--   Los gastos con tarjeta de crédito NO restan de lo disponible (se pagan después);
--   se devuelven aparte en credito_centimos.
CREATE OR REPLACE FUNCTION me_alcanza(p_usuario uuid, p_hoy date DEFAULT current_date)
RETURNS TABLE (
    disponible_centimos  bigint,
    gastado_centimos     bigint,
    credito_centimos     bigint,
    ritmo_diario_centimos bigint,
    fecha_agotamiento    date,      -- NULL si no se agota este mes
    alcanza_fin_de_mes   boolean
) AS $$
WITH p AS (
    SELECT date_trunc('month', p_hoy)::date AS mes_ini,
           (date_trunc('month', p_hoy) + interval '1 month - 1 day')::date AS mes_fin,
           GREATEST(extract(day FROM p_hoy)::int, 1) AS dias
), t AS (
    SELECT
        COALESCE((SELECT saldo_inicial_centimos FROM presupuestos_mensuales
                   WHERE usuario_id = p_usuario AND mes = p.mes_ini), 0)
      + COALESCE((SELECT sum(monto_centimos) FROM movimientos
                   WHERE usuario_id = p_usuario AND tipo = 'ingreso' AND eliminado_en IS NULL
                     AND fecha BETWEEN p.mes_ini AND p_hoy), 0)           AS ingresos,
        COALESCE((SELECT sum(monto_centimos) FROM movimientos
                   WHERE usuario_id = p_usuario AND tipo = 'gasto' AND eliminado_en IS NULL
                     AND medio_pago <> 'tarjeta_credito'
                     AND fecha BETWEEN p.mes_ini AND p_hoy), 0)           AS gasto,
        COALESCE((SELECT sum(monto_centimos) FROM movimientos
                   WHERE usuario_id = p_usuario AND tipo = 'gasto' AND eliminado_en IS NULL
                     AND medio_pago = 'tarjeta_credito'
                     AND fecha BETWEEN p.mes_ini AND p_hoy), 0)           AS credito,
        p.*
      FROM p
)
SELECT (ingresos - gasto)::bigint,
       gasto::bigint,
       credito::bigint,
       (gasto / dias)::bigint,
       CASE WHEN gasto > 0 AND (p_hoy + floor((ingresos - gasto) / (gasto::numeric / dias))::int) <= mes_fin
            THEN p_hoy + floor(GREATEST(ingresos - gasto, 0) / (gasto::numeric / dias))::int
       END,
       (gasto = 0 OR (p_hoy + floor((ingresos - gasto) / (gasto::numeric / dias))::int) > mes_fin)
  FROM t;
$$ LANGUAGE sql STABLE;

-- Ejemplo: SELECT * FROM me_alcanza('<uuid-del-usuario>');
