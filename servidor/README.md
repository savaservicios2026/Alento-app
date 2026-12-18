# Servidor de Alento Reservas (Supabase)

La versión instalable (`pwa/`) usa Supabase cuando existe `servidor/config.json`. La demo (Artifact y plantilla multisector) sigue funcionando sin servidor, y con `?demo` al final de la dirección se abre la demo aunque haya servidor.

## Puesta en marcha (una vez por centro)

1. En supabase.com, crea un proyecto en una región de la UE.
2. **SQL Editor → New query**: pega entero `supabase.sql` y pulsa Run.
3. **Authentication → Sign In / Providers → Email**: desactiva «Confirm email» mientras se prueba. El correo que incluye Supabase gratis solo admite unos pocos emails por hora; para usarlo con clientes reales, configura un SMTP propio (Authentication → Emails → SMTP; Resend o Brevo tienen plan gratuito) y vuelve a activar la confirmación.
4. **Authentication → URL Configuration → Site URL**: `https://savaservicios2026.github.io/Alento-app/`.
5. Copia la Project URL y la anon/publishable key en `servidor/config.json`:
   ```json
   { "url": "https://xxxx.supabase.co", "key": "eyJ… o sb_publishable_…", "center": "alento" }
   ```
   Son públicas por diseño. Nunca pongas aquí la service_role/secret key.
6. `python3 build.py`, copia `pwa/` al repositorio de GitHub Pages, sube la versión de caché de `sw.js` y haz push.
7. Regístrate en la app y, en el SQL Editor, ejecuta la última línea de `supabase.sql` con tu email para pasar a ser recepción. Al entrar como recepción por primera vez se crean las clases de los próximos 14 días a partir del horario de ejemplo.

## Actualizaciones

Cuando cambie `supabase.sql`, vuelve a pegarlo entero en el SQL Editor y pulsa Run: no borra datos. La versión de la app que llama a funciones nuevas (por ejemplo `buy_plan` con código o `check_code`) necesita el SQL actualizado.

## Cómo está hecho

- Tablas con RLS activado y sin políticas: nadie las lee ni escribe directamente. Todo pasa por funciones `security definer` que comprueban quién llama (`hydrate`, `book_class`, `cancel_booking`, `buy_plan`, `push` y las `admin_*`).
- Reservas, lista de espera, devoluciones al bono y promoción automática se deciden en el servidor con la clase bloqueada (`for update`), así que dos personas no pueden coger la última plaza a la vez.
- Los socios no ven quién más está apuntado, solo cuántas plazas quedan.
- Multicentro: cada fila lleva `center_id`; el centro de cada app se fija en `config.json`.
- `centers.test_payments = true`: sin Stripe conectado, los pagos de la app son de prueba y suman clases. Con Stripe conectado se cobra por Stripe (ver abajo). Recepción sigue sumando clases cobradas en el mostrador con «Añadir clases» en la ficha.
- Cada 20 s la app solo pregunta `my_rev()` (contador de cambios del centro, subido por triggers) y descarga `hydrate()` cuando cambia o cada 10 min. Foto y firma viajan como "@huella" y se piden una vez con `client_media()`.
- En `cfg` se guardan también los Ajustes de Recepción: equipo (`staff`), bonos (`plans`, con `until` y `limit` para preventa), códigos (`codes`, ocultos a los socios), clases de prueba al registrarse (`trial`) y fecha de apertura (`open`, el horario empieza ese día).

- Fichajes (registro de jornada): `clock_events`, nunca se borran; las correcciones de recepción son fichajes manuales con motivo. Recepción da acceso en Ajustes → Equipo (`admin_set_staff`) y el monitor crea su cuenta con «Crea tu acceso para fichar» (role `staff`). La ubicación solo se toma al fichar.

### Equipo: ficha del trabajador y documentos
- `profiles.worker` (jsonb) guarda datos personales y laborales. `save_worker(uid,data)`: recepción edita todo; el trabajador solo sus datos personales (puesto, contrato, alta, jornada y notas se conservan).
- Documentos en Storage, bucket privado `equipo` (10 MB por archivo), ruta `centro/perfil/carpeta/fecha-nombre`, carpetas `contratos`, `nominas`, `personal`.
- Políticas con `equipo_access(name, write)`: admin todo en su centro; el trabajador lee lo suyo y solo sube/borra en `personal`.

### Página pública y pegatina
- `?info` muestra horario semanal, tarifas, clase de prueba, apertura y contacto sin iniciar sesión. Datos de `public_info(center)`, la única función abierta a `anon` (no devuelve clientes ni códigos).
- Ajustes → «Página pública y pegatina»: contacto (`cfg.contact`: dir, tel, wa, insta) y botón «Imprimir pegatina» (A5 con el QR a `?info`).

### Gestión: estadísticas, premios, contabilidad y tienda
- Pestaña Gestión (solo recepción) con `admin_stats(meses)`: clases pasadas (cupo, reservas, entradas con QR), clientes (total, con QR, primera, última, por mes), altas, cobros, gastos y premios. La app calcula los periodos.
- Clases hechas = reservas confirmadas de clases ya empezadas (no depende de leer el QR).
- Premios: `cfg.rewards` [{id, name, n, period 'mes'|'total', credits, gift, on}]. `award_rewards` los da al abrir la app el cliente (hydrate) o al abrir Gestión; tabla `rewards_won` (única por persona, premio y periodo). Las clases se suman al bono; el regalo queda «por entregar».
- Historial: `client_history(uid)` (el propio cliente o recepción).
- Contabilidad: ingresos de `payments` (forma de pago agrupada en Efectivo, Tarjeta, Bizum, Transferencia, Otros), gastos en `expenses` (`admin_expense`, `admin_expense_del`), cobros a mano con `admin_income`. Excel (CSV con «;»).
- Tienda: productos en `cfg.products` [{id, name, price, sizes, desc, cat, photo, on}], fotos en el bucket público `tienda`. `shop_order` pone el precio desde cfg y crea el pedido (`orders`) y el cobro; `admin_order_status` (pendiente, listo, entregado, cancelado).

### Recordatorio de clases el día anterior
- Ajustes → «Recordatorio de clases»: `cfg.remind` {on, hour}. `cfg.url` (enlace de la app para el botón del correo) se guarda solo al guardar Ajustes.
- pg_cron ejecuta `send_reminders()` cada hora (minuto 5, trabajo «recordatorios-clases»). Cuando en Madrid ya es la hora elegida, cada reserva confirmada de mañana sin `bookings.reminded` recibe un aviso en la app (`notifs`) y, si hay correo configurado y la persona no lo ha quitado en Mi ficha (`ficha.noRemind`), un correo por la API de Brevo con pg_net (`send_mail`). Quien entra desde la lista de espera más tarde lo recibe en la hora siguiente.
- Correo: tabla `mail_settings` (clave de Brevo, remitente, respuestas), sin acceso desde la app. Recepción la rellena en Ajustes (`admin_mail_save`, la clave solo vuelve como «…últimos 4»), y `admin_mail_test` + `admin_mail_status` mandan un correo de prueba a su email y leen la respuesta de Brevo.
- El remitente tiene que ser de un dominio autenticado en Brevo (alentopilates.es: registros DNS en Dinahosting). Brevo gratis: 300 correos al día.

### Pagos reales con Stripe
- Sin servidor aparte: la base de datos llama a la API de Stripe con la extensión `http` (versión de API fijada: 2025-03-31.basil). La clave secreta va en la tabla `stripe_settings` (sin acceso desde la app); recepción la pega en Ajustes → «Pagos con tarjeta (Stripe)» (`admin_stripe_save`, «borrar» desconecta) y la comprueba con `admin_stripe_test` (nombre de la cuenta, texto del extracto y modo). `sk_test_…` = modo de prueba; `sk_live_…` = cobros reales.
- Compra: `stripe_checkout(kind, plan, code, items, return)` calcula el precio en el servidor (bono con código, tienda con precios de Ajustes) y crea una sesión de Stripe Checkout; la app abre su enlace. Tipos: `plan` (bono, o cuota si el bono es `recurring`), `gift` (regalar un bono: al pagar sale un código `REGALO-XXXXXX` del 100 % y un uso para ese bono, guardado en `cfg.codes` con `bought`), `shop` (pedido de la tienda).
- Vuelta: Stripe redirige a `app/?pago=cs_…` y la app llama a `stripe_confirm(id)`, que pregunta a Stripe y, si está pagado, apunta el cobro una sola vez (`payments.stripe_ref` único) con `stripe_fulfil`. Si la persona no vuelve, pg_cron («stripe-pagos», cada 2 min) ejecuta `stripe_sync()`. `?pago=no` = cancelado.
- Cuotas: suscripción mensual de Stripe, cobrada de fecha a fecha (el día en que se contrató). Un código promocional en una cuota es un cupón de Stripe de una vez (solo primer mes). Cada hora (minuto 20, «stripe-cuotas») `stripe_renewals()` apunta los recibos pagados nuevos y suma las clases del mes, avisa si un cobro falla (past_due) y quita la cuota si Stripe la da por terminada. Bajas: el socio no puede cancelar desde la app (regla de Alento: avisa a recepción con 15 días de antelación); recepción la tramita en la ficha del cliente con `admin_sub_cancel(uid, 'period'|'next'|'resume')` (fin del mes pagado, después del próximo cobro, o anular la baja). `admin_baja` cancela la suscripción en Stripe.
- Con Stripe conectado, `buy_plan` solo acepta lo que sale gratis (códigos del 100 %) y `shop_order` solo pedidos «En recepción». Sin Stripe, `centers.test_payments` sigue decidiendo si los pagos de la app son de prueba.

### Cuotas por días fijos y clases recuperables (17/12)
- Una cuota (bono con `recurring`) no da clases contadas: da `days` días por semana (1-3) con día, hora y actividad fijos (`type` opcional limita la actividad). Al suscribirse se eligen en la app (`subs.slots` = [{d, t, k}]); `slots_check` comprueba que existen en el horario semanal, que son días distintos y que quedan plazas fijas (cuotas activas en ese hueco < cupo).
- `fixed_book(uid)` apunta al socio (bookings.src = 'fixed', sin gastar clases) a sus clases del periodo pagado (hasta `subs.next`, o `subs.ends` si hay baja). Se llama al pagar, al renovar, en `hydrate` y cada hora (pg_cron «clases-fijas», minuto 40, `fixed_book_all`). Los meses de 5 semanas tienen 5 clases. `fixed_skips` evita volver a apuntar una clase cancelada. Si la clase está llena, se le da una recuperable.
- Cancelar una clase fija con la antelación de Ajustes (`cfg.cancel`, 20 h) da una clase recuperable (`recoveries`) que vale hasta el final del mes siguiente, como mucho `cfg.recov` (2) por mes. Al reservar se gasta antes una recuperable que el bono (`take_credit`).
- Precio de bienvenida (fundadores): `intro` (€/mes) durante `introMonths` meses (3). En Stripe es un cupón de importe fijo que se repite esos meses; no admite además un código promocional.
- Baja: el socio la solicita en la app con 10 días de antelación y recepción la tramita (`admin_sub_cancel`); al terminar se quitan sus clases fijas posteriores (`fixed_unbook`).

### Sesiones privadas, dúo y descuento familiar (17/12)
- Recepción crea sesiones sueltas en Horario → «Añadir sesión privada» (`admin_class_add`: `classes.extra`, y `for_profile` si es solo para un socio, que recibe un aviso y es el único que la ve). Guardar Ajustes no las borra. «Anular sesión» (`admin_class_del`) devuelve las clases a quien la tenía reservada.
- Acompañante: en una actividad con «dúo» o «pareja» en el nombre, `book_class(id, true)` reserva para 2 (`bookings.guests = 1`): ocupa 2 plazas (`seats`) y gasta 2 clases; no va a lista de espera. Cancelar a tiempo devuelve las 2 (`give_back`).
- Bonos de una actividad: un bono (no cuota) con `type` (Ajustes → «Solo para») suma sus clases en `profiles.tcredits` ({"Privada dúo": 2}) y solo valen para esa actividad. Si existe un bono así, esa actividad solo se reserva con él (`type_only`); si no, con el bono normal. «Añadir clases» en la ficha también los suma (`admin_add_credits(..., p_type)`).
- Descuento familiar: `profiles.family`, lo marca recepción en la ficha (`admin_set_family`). `cfg.family` (%, 10 por defecto, en Ajustes). Se aplica en `buy_plan`, en `plan_quote`/`stripe_checkout` (no en regalos) y en todos los meses de la cuota: en Stripe el precio de la suscripción ya lleva el descuento; al marcarlo o quitarlo con una cuota activa se cambia el precio de la suscripción para los próximos cobros (sin prorratear).

## Pendiente

- Archivos adjuntos: de momento se guarda solo el nombre (falta Supabase Storage).
- Notificaciones push.
- Firma del QR en el servidor (ahora la clave va en la app).

## Inicio de venta de bonos y cuotas (18/12)

En Ajustes → Bonos, cada bono o cuota tiene «A la venta desde» (fecha y hora de Madrid). Antes de esa hora la app enseña el precio con «A la venta el …» y el botón «Próximamente», y el servidor rechaza la compra (PLAN_NOT_YET), también en Stripe. «Regalar» (tarjetas regalo) sí funciona antes de esa fecha. Hay que volver a ejecutar supabase.sql.
