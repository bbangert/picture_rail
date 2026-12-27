---
title: Energy
description: Today's energy in your home, from Home Assistant's energy dashboard.
---

If Home Assistant has an energy dashboard, the frame can show today's
energy at a glance.

:::note
Energy is shown with the frame in landscape.
:::

## Opening it

Open the panel and stay on the Overview. Tap **ENERGY** at the top. With
electricity in your energy dashboard, the button also shows how much your
home has used today.

If there is no **ENERGY** button, first check that the frame is connected
to Home Assistant, and give it a moment after starting. If it still
isn't there, Home Assistant has no energy dashboard yet: set it up there
and the button appears.

## What it shows

### Where the energy went

A drawing with one box for each part of your home's energy that Home
Assistant knows about. Lines join the boxes and carry today's amounts. A
light runs along a line in the direction the energy went. A dim line
carried nothing.

| Box | The large number | Below it |
| --- | --- | --- |
| GRID | Taken from the grid today | NOW: the power coming from the grid at the moment. RETURNED: sent back to the grid. COST. |
| HOME | Used by your home today | SELF-SUFFICIENT: how much of it didn't come from the grid. SOLAR USED: how much of your solar energy you used yourself. |
| SOLAR | Made by your panels today | TO HOME and TO GRID. |
| BATTERY | Taken out of the battery today | IN, FROM SOLAR and FROM GRID. |
| GAS, WATER | Used today | COST. |

Electricity is in kWh. Gas and water are in the units Home Assistant uses.

### Today

Two bars: **Self-sufficiency** and **Solar used at home**, each as a
percentage.

### Hourly use

A bar for each hour of today. Above the line: energy **from the grid** and
from **solar**. Below the line: energy **returned** to the grid.
